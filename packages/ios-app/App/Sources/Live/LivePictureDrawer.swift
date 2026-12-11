import AgentSwitchKit
import AgentSwitchLive
import SwiftUI
import UIKit

/// Draws the members' chosen avatars for the Live Activity (user #432, #433: 灵动岛上的头像要和群里的一样) into the app
/// group's folder, as the rooms draw them, about 64 px: the state names them, the widget reads them. A picture is drawn
/// once (its name is made from what it shows); what the feed no longer shows goes. Where the build has no app group (a
/// signature without it), nothing is drawn and the state names nothing: the activity draws the faces as before.
@MainActor
enum LivePictureDrawer {
    static let side: CGFloat = 32
    static let scale: CGFloat = 2

    /// The names of the pictures now there, after drawing what was missing and taking away the rest.
    static func draw(_ pictures: [String: RoomAvatar], classic: Bool, in folder: URL? = LivePictures.folder) -> Set<String> {
        guard let folder else { return [] }
        let files = FileManager.default
        if !pictures.isEmpty { try? files.createDirectory(at: folder, withIntermediateDirectories: true) }
        var there: Set<String> = []
        for (name, avatar) in pictures {
            guard let url = LivePictures.url(name, in: folder) else { continue }
            if files.fileExists(atPath: url.path) { there.insert(name); continue }
            let view = RoomFaceView(face: nil, side: side, avatar: avatar, handle: nil)
                .environment(\.interfaceLook, classic ? .classic : .pixel)
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            if let png = renderer.uiImage?.pngData(), (try? png.write(to: url, options: .atomic)) != nil { there.insert(name) }
        }
        // Only what is in use stays.
        for url in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !there.contains(url.deletingPathExtension().lastPathComponent) {
            try? files.removeItem(at: url)
        }
        return there
    }
}
