import Foundation
import SwiftestModel
@testable import SwiftestPlatform
import Testing

private func qualityFixture() throws -> ScratchDirectoryOwner {
    let scratch = try ScratchDirectoryOwner(
        parent: "/private/tmp",
        name: "swiftest-quality-" + String(PlatformClock.monotonicNanoseconds().rawValue)
    )
    let project = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
    let source = try FileSystemBoundary.read(path: project + "/Scripts/quality")
    try FileSystemBoundary.write(
        source, relativePath: ArtifactPath.parse("Scripts/quality"), capability: scratch.issueWriteCapability()
    )
    for directory in ["Plugins", "Sources", "Tests", "Fixtures", "SwiftestProofs", ".githooks", ".github", "docs"] {
        try FileSystemBoundary.write(
            Data(), relativePath: ArtifactPath.parse(directory + "/probe"), capability: scratch.issueWriteCapability()
        )
    }
    for file in ["Package.swift", "SwiftestProofs.lean", "lakefile.toml", "lean-toolchain", ".gitignore"] {
        try FileSystemBoundary.write(
            Data(), relativePath: ArtifactPath.parse(file), capability: scratch.issueWriteCapability()
        )
    }
    let swift = "#!/bin/sh\nprintf 'swift %s\\n' \"$*\" >>\"$QUALITY_TRACE\"\n"
    try FileSystemBoundary.write(
        Data(swift.utf8), relativePath: ArtifactPath.parse("bin/swift"), capability: scratch.issueWriteCapability()
    )
    let script = """
    #!/bin/sh
    name=${0##*/}
    printf '%s%s\\n' "$name" "${*:+ $*}" >>"$QUALITY_TRACE"
    if test "${FAIL_PHASE:-}" = "$name"; then exit 19; fi
    if test "${CHANGE_PHASE:-}" = "$name"; then printf 'changed\\n' >Sources/probe; fi
    """
    for name in ["platform-check", "compile-fail", "mutate-laws", "formal-check", "dogfood"] {
        try FileSystemBoundary.write(
            Data(script.utf8), relativePath: ArtifactPath.parse("Scripts/" + name), capability: scratch.issueWriteCapability()
        )
    }
    let prepared = try ProcessBoundary.run(
        executable: "/bin/chmod", arguments: ["-R", "+x", scratch.path], workingDirectory: nil
    )
    #expect(prepared.exitCode == 0)
    return scratch
}

private func runQuality(
    root: String, arguments: [String] = [], environment: [String] = []
) throws -> Int32 {
    do {
        let output = try ProcessBoundary.run(
        executable: "/usr/bin/env",
        arguments: ["PATH=" + root + "/bin:/usr/bin:/bin", "QUALITY_TRACE=" + root + "/trace"]
            + environment + ["/bin/sh", root + "/Scripts/quality"] + arguments,
        workingDirectory: root
        )
        return output.exitCode
    } catch PlatformError.processExit(_, let code, _) {
        return code
    }
}

@Test
func qualityPhasesPartitionTheCompleteCampaignWithoutDroppingCommands() throws {
    let whole = try qualityFixture()
    let complete = try runQuality(root: whole.path)
    #expect(complete == 0)
    let expected = """
    swift build --disable-sandbox --disable-index-store -j 4
    platform-check
    swift test --disable-sandbox --disable-index-store -j 4
    swift run --disable-sandbox --disable-index-store -j 4 swiftest laws . --formal
    compile-fail
    mutate-laws --phase mutations
    mutate-laws --phase proof-toolchain
    formal-check
    dogfood

    """
    let wholeTrace = try FileSystemBoundary.read(path: whole.path + "/trace")
    #expect(wholeTrace == Data(expected.utf8))
    let shards = try qualityFixture()
    for phase in ["source", "mutations", "proof-toolchain", "formal", "dogfood"] {
        let result = try runQuality(root: shards.path, arguments: ["--phase", phase])
        #expect(result == 0)
    }
    #expect(try FileSystemBoundary.read(path: shards.path + "/trace") == wholeTrace)
}

@Test
func qualityRejectsUnknownPhasesBeforeExecutingCommands() throws {
    let fixture = try qualityFixture()
    let result = try runQuality(root: fixture.path, arguments: ["--phase", "unknown"])
    #expect(result == 2)
    let entries = try FileSystemBoundary.list(path: fixture.path)
    #expect(!entries.contains("trace"))
}

@Test
func qualityPreservesPhaseFailureAndChecksSourceIntegrity() throws {
    let fixture = try qualityFixture()
    let failed = try runQuality(
        root: fixture.path, arguments: ["--phase", "formal"], environment: ["FAIL_PHASE=formal-check"]
    )
    #expect(failed == 19)
    #expect(try FileSystemBoundary.read(path: fixture.path + "/trace") == Data("formal-check\n".utf8))
    let changed = try runQuality(
        root: fixture.path, arguments: ["--phase", "dogfood"], environment: ["CHANGE_PHASE=dogfood"]
    )
    #expect(changed != 0)
}

private func checkoutScript(step: String, file: String = "quality") throws -> String {
    let project = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
    let data = try FileSystemBoundary.read(path: project + "/.github/workflows/" + file + ".yml")
    let workflow = String(decoding: data, as: UTF8.self)
    let sections = workflow.components(separatedBy: "        id: " + step + "\n")
    let section = try #require(sections.count == 2 ? sections.last : nil)
    let block = try #require(section.components(separatedBy: "\n      - name:").first)
    let lines = block.components(separatedBy: "        run: |\n")
    let run = try #require(lines.count == 2 ? lines.last : nil)
    return run.components(separatedBy: "\n")
        .prefix { $0.isEmpty || $0.hasPrefix("          ") }
        .map { String($0.dropFirst(10)) }
        .joined(separator: "\n")
}

@Test
func workflowsRestrictPinnedXcodeSelectionToHostedRunners() throws {
    let quality = try checkoutScript(step: "select-xcode")
    let release = try checkoutScript(step: "select-xcode", file: "release")
    #expect(quality == release)
    let parts = quality.components(separatedBy: "test -L /Applications/Xcode.app")
    let preflight = try #require(parts.count == 2 ? parts.first : nil)
    try #require(!preflight.contains("sudo"))
    let fixture = try qualityFixture()
    for kind in ["self-hosted", "", "github-hosted"] {
        let status = try checkoutStatus(preflight, root: fixture.path, environment: ["RUNNER_ENVIRONMENT=" + kind])
        #expect((status == 0) == (kind == "github-hosted"))
    }
    #expect(quality.contains("ln -sfn /Applications/Xcode_27.app /Applications/Xcode.app"))
    #expect(quality.contains("xcode-select --switch /Applications/Xcode_27.app"))
}

@Test
func workflowsReportMissingExternalChecksAndPreserveFailure() throws {
    for file in ["quality", "release"] {
        let script = try checkoutScript(step: "external-package", file: file)
        for present in [false, true] {
            let fixture = try qualityFixture()
            let target = "Sources/.build/dogfood/njutest/fast-anser"
            if present {
                try FileSystemBoundary.write(
                    Data(), relativePath: ArtifactPath.parse(target + "/Package.swift"),
                    capability: fixture.issueWriteCapability()
                )
            }
            let trace = fixture.path + "/trace"
            let status = try checkoutStatus(
                "(\nset -e\n" + script + "\n) >\"$RUNNER_TEMP/output\"", root: fixture.path,
                environment: ["QUALITY_TRACE=" + trace, "FAIL_PHASE=dogfood"]
            )
            #expect(status == 19)
            let calls = try FileSystemBoundary.read(path: trace)
            #expect(String(decoding: calls, as: UTF8.self) == "dogfood " + fixture.path + "/" + target + "\n")
            let output = try FileSystemBoundary.read(path: fixture.path + "/output")
            let warning = String(decoding: output, as: UTF8.self).contains("::warning::")
            #expect(warning == !present)
        }
    }
}

@Test
func checkoutRecordsImageOwnershipBeforeCreation() throws {
    let fixture = try qualityFixture()
    let setup = try checkoutScript(step: "checkout-volume")
    let script = """
    diskutil() {
        test "$1 $2" = "image create" || return 99
        test -s "$GITHUB_OUTPUT" || return 98
        local directory
        IFS= read -r directory < "$GITHUB_OUTPUT"
        directory=${directory#directory=}
        test -d "$directory" || return 97
        test "${!#}" = "$directory/checkout.sparsebundle" || return 96
        mkdir "$directory/checkout.sparsebundle"
        return 42
    }
    """ + "\n" + setup
    let status = try checkoutStatus(script, root: fixture.path)
    #expect(status == 42)
}

@Test
func checkoutCleanupHandlesFailedSetupAndProtectsUnrelatedMounts() throws {
    let fixture = try qualityFixture()
    let cleanup = try checkoutScript(step: "checkout-cleanup")
    let directory = fixture.path + "/swiftest-source.ABCD1234"
    let mocks = """
    mkdir -p "$IMAGE_DIRECTORY/checkout.sparsebundle"
    mount() {
        if test "$SCENARIO" != empty && ! test -f ejected; then
            printf '/dev/disk42s1 on %s (apfs, local, noatime)\\n' "$GITHUB_WORKSPACE"
        fi
    }
    diskutil() {
        case "$1" in
            info) printf 'properties' ;;
            eject) test "$SCENARIO" = own && test "$2" = "$GITHUB_WORKSPACE" && touch ejected ;;
            *) return 100 ;;
        esac
    }
    plutil() {
        case "$2" in
            MountPoint) printf '%s' "$GITHUB_WORKSPACE" ;;
            DeviceIdentifier) printf 'disk42s1' ;;
            VolumeName)
                if test "$SCENARIO" = own; then basename "$IMAGE_DIRECTORY"; else printf foreign; fi ;;
            *) return 100 ;;
        esac
    }
    """
    for scenario in ["foreign", "empty", "own"] {
        let status = try checkoutStatus(
            mocks + "\n" + cleanup, root: fixture.path,
            environment: ["IMAGE_DIRECTORY=" + directory, "SCENARIO=" + scenario]
        )
        let preserved = try checkoutStatus(
            "test -d swiftest-source.ABCD1234/checkout.sparsebundle", root: fixture.path
        ) == 0
        #expect((status != 0) == (scenario == "foreign"))
        #expect(preserved == (scenario == "foreign"))
        let ejected = try checkoutStatus("test -f ejected", root: fixture.path) == 0
        #expect(ejected == (scenario == "own"))
    }
}

@Test
func checkoutCleanupRecoversOnlyTheCampaignProofVolumes() throws {
    let cleanup = try checkoutScript(step: "checkout-cleanup")
    let mocks = """
    proof="$IMAGE_DIRECTORY/swiftest-proof-volume-42"
    mkdir -p "$proof/proofs.sparsebundle" "$proof/volume"
    mount() {
        if test "$SCENARIO" != empty && ! test -f ejected; then
            printf '/dev/disk42s1 on %s (apfs, local, noatime)\\n' "$proof/volume"
        fi
    }
    diskutil() {
        case "$1" in
            info) test "$3" = "$proof/volume" && printf properties ;;
            eject) test "$2" = "$proof/volume" && touch ejected ;;
            *) return 100 ;;
        esac
    }
    plutil() {
        case "$2" in
            MountPoint) printf '%s/volume' "$proof" ;;
            DeviceIdentifier) printf disk42s1 ;;
            VolumeName)
                if test "$SCENARIO" = own; then basename "$proof"; else printf foreign; fi ;;
            *) return 100 ;;
        esac
    }
    """
    for scenario in ["own", "empty", "foreign"] {
        let fixture = try qualityFixture()
        let directory = fixture.path + "/swiftest-source.ABCD1234"
        let status = try checkoutStatus(
            mocks + "\n" + cleanup, root: fixture.path,
            environment: ["IMAGE_DIRECTORY=" + directory, "SCENARIO=" + scenario]
        )
        #expect((status != 0) == (scenario == "foreign"))
        let preserved = try checkoutStatus(
            "test -d swiftest-source.ABCD1234/swiftest-proof-volume-42/proofs.sparsebundle",
            root: fixture.path
        ) == 0
        #expect(preserved == (scenario == "foreign"))
        let ejected = try checkoutStatus("test -f ejected", root: fixture.path) == 0
        #expect(ejected == (scenario == "own"))
    }
}

@Test
func checkoutCleanupContinuesAfterAnEjectFailure() throws {
    let cleanup = try checkoutScript(step: "checkout-cleanup")
    let mocks = """
    first="$IMAGE_DIRECTORY/swiftest-proof-volume-11"
    second="$IMAGE_DIRECTORY/swiftest-proof-volume-22"
    mkdir -p "$IMAGE_DIRECTORY/checkout.sparsebundle" "$first/proofs.sparsebundle" "$first/volume"
    mkdir -p "$second/proofs.sparsebundle" "$second/volume"
    mount() {
        printf '/dev/disk42s1 on %s (apfs, local, noatime)\\n' "$BUSY"
    }
    diskutil() {
        case "$1" in
            info) test "$3" = "$BUSY" && printf properties ;;
            eject) test "$2" = "$BUSY" && touch attempted; return 42 ;;
            *) return 100 ;;
        esac
    }
    plutil() {
        case "$2" in
            MountPoint) printf '%s' "$BUSY" ;;
            DeviceIdentifier) printf disk42s1 ;;
            VolumeName)
                if test "$BUSY" = "$GITHUB_WORKSPACE"; then basename "$IMAGE_DIRECTORY"; else basename "$first"; fi ;;
            *) return 100 ;;
        esac
    }
    """
    for checkout in [true, false] {
        let fixture = try qualityFixture()
        let directory = fixture.path + "/swiftest-source.ABCD1234"
        let busy = checkout ? fixture.path + "/Sources" : directory + "/swiftest-proof-volume-11/volume"
        let status = try checkoutStatus(
            mocks + "\n" + cleanup, root: fixture.path,
            environment: ["IMAGE_DIRECTORY=" + directory, "BUSY=" + busy]
        )
        #expect(status != 0)
        #expect(try checkoutStatus("test -f attempted", root: fixture.path) == 0)
        let child = checkout ? "checkout.sparsebundle" : "swiftest-proof-volume-11/proofs.sparsebundle"
        #expect(try checkoutStatus("test -d " + directory + "/" + child, root: fixture.path) == 0)
        let recovered = "test ! -e " + directory + "/swiftest-proof-volume-22"
        #expect(try checkoutStatus(recovered, root: fixture.path) == 0)
    }
}

@Test
func checkoutRejectsAReportedAttachmentWithoutAMount() throws {
    let fixture = try qualityFixture()
    let setup = try checkoutScript(step: "checkout-volume")
    let script = """
    diskutil() {
        if test "$1" = image; then return 0; fi
        /usr/sbin/diskutil "$@"
    }
    """ + "\n" + setup
    let status = try checkoutStatus(script, root: fixture.path)
    #expect(status == 1)
}

private func checkoutStatus(_ script: String, root: String, environment: [String] = []) throws -> Int32 {
    do {
        return try ProcessBoundary.run(
            executable: "/usr/bin/env",
            arguments: [
                "RUNNER_TEMP=" + root, "GITHUB_WORKSPACE=" + root + "/Sources",
                "GITHUB_OUTPUT=" + root + "/outputs",
            ] + environment + ["/bin/bash", "-c", script],
            workingDirectory: root
        ).exitCode
    } catch PlatformError.processExit(_, let code, _) {
        return code
    }
}
