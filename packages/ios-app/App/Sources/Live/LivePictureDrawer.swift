import AgentSwitchKit
import AgentSwitchLive
import SwiftUI
import UIKit

/// Draws the members' chosen avatars for the Live Activity (user #432: 灵动岛上的头像要和群里的一样) into the app group's
/// folder, as the rooms draw them, on the activity's dark ground: the state names them, the widget reads them. A picture
/// is drawn once (its name is made from what it shows); ones not used for a week go.
@MainActor
enum LivePictureDrawer {
    /// 40 pt at 3x: the largest the activity shows a face (the message's 38 pt).
    static let side: CGFloat = 40
    static let keptFor: TimeInterval = 7 * 24 * 3600

    static func draw(_ pictures: [String: RoomAvatar], classic: Bool, in folder: URL? = LivePictures.folder) {
        guard !pictures.isEmpty, let folder else { return }
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, avatar) in pictures {
            guard let url = LivePictures.url(name, in: folder) else { continue }
            if let at = (try? files.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
                // Still in use: kept another week (touched once a day at most).
                if Date().timeIntervalSince(at) > 24 * 3600 { try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
                continue
            }
            let view = RoomFaceView(face: nil, side: side, avatar: avatar, handle: nil)
                .environment(\.interfaceLook, classic ? .classic : .pixel)
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            guard let png = renderer.uiImage?.pngData() else { continue }
            try? png.write(to: url, options: .atomic)
        }
        prune(folder)
    }

    /// What has not been used for a week goes.
    private static func prune(_ folder: URL) {
        let files = FileManager.default
        guard let all = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in all {
            let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(at) > keptFor { try? files.removeItem(at: url) }
        }
    }
}
