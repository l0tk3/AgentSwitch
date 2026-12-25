import XCTest
@testable import AgentSwitchMacCore

final class AppContainerPathTests: XCTestCase {
    private let home = "/Users/alice"

    func testProtectedMacOSAppSandboxAndTCCPathsRequireLocalCopy() {
        let protected = [
            "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9/abc/Message/MessageTemp/img.jpg",
            "/Users/alice/Library/Containers/com.tencent.qq/Data/photo.png",
            "/Users/alice/Library/Group Containers/group.com.apple.notes/att.png",
            "/Users/alice/Library/Application Scripts/com.example.app/run.sh",
            "/Users/alice/Library/Mail/V10/att/invoice.pdf",
            "/Users/alice/Library/Messages/Attachments/ab/01/photo.heic",
            "/Users/alice/Library/Calendars/event.ics",
            "/Users/alice/Library/Reminders/item.png",
            "/Users/alice/Library/Photos/export.jpg",
            "/Users/alice/Pictures/Photos Library.photoslibrary/originals/A/img.heic",
            "/var/folders/ab/cdef1234/T/WeChat/screenshot.png",
            "/private/var/folders/ab/cdef1234/T/com.apple.Preview/paste.png",
            // Case-insensitive macOS filesystem matching
            "/Users/alice/library/containers/com.tencent.xinWeChat/a.png",
        ]
        for path in protected {
            XCTAssertTrue(AppContainerPath.needsLocalCopy(path, home: home), "Expected needsLocalCopy=true for \(path)")
        }
    }

    func testDotDotTraversalIntoContainerIsCaught() {
        XCTAssertTrue(AppContainerPath.needsLocalCopy("/Users/alice/Desktop/../Library/Containers/com.tencent.xinWeChat/img.png", home: home))
        XCTAssertTrue(AppContainerPath.needsLocalCopy("/Users/alice/Projects/app/../../Library/Group Containers/group.app/a.png", home: home))
        XCTAssertTrue(AppContainerPath.needsLocalCopy("/tmp/../var/folders/xx/yy/T/drop.png", home: home))
        XCTAssertTrue(AppContainerPath.needsLocalCopy("/Users/alice/Desktop/../Library/Containers/com.foo/img.png", home: home + "/"))
    }

    func testAgentSwitchOwnDataRootIsExcluded() {
        XCTAssertFalse(AppContainerPath.needsLocalCopy("/Users/alice/Library/Application Support/AgentSwitch/room-files/r1/pic.png", home: home))
        XCTAssertFalse(AppContainerPath.needsLocalCopy("/Users/alice/Library/Application Support/AgentSwitch/uploads/a.png", home: home))
        XCTAssertFalse(AppContainerPath.needsLocalCopy("/Users/alice/Library/Application Support/AgentSwitch", home: home))
    }

    func testNormalUserFoldersAndPrefixBoundariesStayZeroCopy() {
        let normal = [
            "/Users/alice/Desktop/screenshot.png",
            "/Users/alice/Documents/spec.md",
            "/Users/alice/Downloads/archive.zip",
            "/Users/alice/Projects/AgentSwitch/README.md",
            "/Users/alice/Pictures/vacation.jpg",
            "/Users/alice/Library/ContainersBackup/foo.png",
            "/Users/alice/Library/Group ContainersExtra/foo.png",
            "/var/folders-custom/a.png",
            "/tmp/test-image.png",
            "",
            "Library/Containers/relative.png",
        ]
        for path in normal {
            XCTAssertFalse(AppContainerPath.needsLocalCopy(path, home: home), "Expected needsLocalCopy=false for \(path)")
        }
    }

    func testSymlinkIntoContainerIsCaught() throws {
        // Use /tmp (outside /var/folders/) so only the symlink target triggers container classification.
        let tmp = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("app-container-sym-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let containerFile = tmp.appendingPathComponent("Library/Containers/com.wechat/Data/pic.png")
        try FileManager.default.createDirectory(at: containerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: containerFile)

        let desktopDir = tmp.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopDir, withIntermediateDirectories: true)
        let normalFile = desktopDir.appendingPathComponent("normal.png")
        try Data("ok".utf8).write(to: normalFile)
        XCTAssertFalse(AppContainerPath.needsLocalCopy(normalFile.path, home: tmp.path))

        let link = desktopDir.appendingPathComponent("pic-link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: containerFile)
        XCTAssertTrue(AppContainerPath.needsLocalCopy(link.path, home: tmp.path))

        // Symlink placed inside AgentSwitch's own directory pointing into a container must still require staging.
        let asDir = tmp.appendingPathComponent("Library/Application Support/AgentSwitch/room-files/r1", isDirectory: true)
        try FileManager.default.createDirectory(at: asDir, withIntermediateDirectories: true)
        let sneakyLink = asDir.appendingPathComponent("sneaky.png")
        try FileManager.default.createSymbolicLink(at: sneakyLink, withDestinationURL: containerFile)
        XCTAssertTrue(AppContainerPath.needsLocalCopy(sneakyLink.path, home: tmp.path))
    }
}
