import Foundation
import XCTest
@testable import StacioApp

final class SSHDirectoryMountTests: XCTestCase {
    func testRemoteMountPassesDirectoryNamesAndVerifiesOwnershipBeforeUnmount() throws {
        let fm = FileManager.default
        let fixture = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        func executable(_ name: String, _ body: String) throws {
            let url = fixture.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        try executable("findmnt", #"test "$4" = "$MOUNT_TARGET" && cat "$MOUNT_STATE""#)
        try executable("realpath", #"printf '%s\n' "$3""#)
        try executable("timeout", #"shift; exec "$@""#)
        try executable("sshfs", """
        [ "$1" = '-o' ] && [ "$3" = "$MOUNT_SOURCE" ] && [ "$4" = "$MOUNT_TARGET" ] || exit 91
        case "$2" in *StrictHostKeyChecking=yes*BatchMode=yes*|*BatchMode=yes*StrictHostKeyChecking=yes*) ;; *) exit 92;; esac
        case "$2" in *,ro,*) ;; *) exit 93;; esac
        printf '%s fuse.sshfs\\n' "$MOUNT_ID" > "$MOUNT_STATE"
        """)
        try executable("umount", #"rm "$MOUNT_STATE""#)

        let remote = fixture.appendingPathComponent("remote's share").path
        let local = fixture.appendingPathComponent("Mac's source").path
        let profile = try SSHDirectoryMount(direction: .macToRemote, remotePath: remote, localPath: local,
                                            macEndpoint: "user@[::1]", readOnly: true, reconnect: true).validated()
        let state = fixture.appendingPathComponent("state")
        func run(_ operation: SSHDirectoryMountRunner.Operation) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", SSHDirectoryMountRunner.remoteCommand(profile, operation: operation)]
            process.environment = ["PATH": "\(fixture.path):/bin:/usr/bin", "MOUNT_STATE": state.path,
                                   "MOUNT_TARGET": remote, "MOUNT_SOURCE": "user@[::1]:\(local)", "MOUNT_ID": profile.sourceID]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        XCTAssertEqual(try run(.status), 10)
        XCTAssertEqual(try run(.mount), 0)
        XCTAssertEqual(try run(.status), 0)
        XCTAssertEqual(try run(.unmount), 0)
        try "other fuse.sshfs\n".write(to: state, atomically: true, encoding: .utf8)
        XCTAssertEqual(try run(.unmount), 11)
        XCTAssertTrue(fm.fileExists(atPath: state.path))
    }
}
