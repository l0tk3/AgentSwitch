import Foundation

/// The New Terminal sheet's folder, kept for each Mac under its fingerprint (lead #4448; Android's `TerminalFolders.kt`):
/// a path of one Mac is nothing on another. A Mac with none kept gives "" — never another's.
public struct TerminalFolders {
    /// The one folder kept for all Macs, before.
    static let before = "terminal.folder"
    static func key(_ mac: String) -> String { "\(before).\(mac)" }

    private let kept: UserDefaults

    public init(_ kept: UserDefaults = .standard) { self.kept = kept }

    public func folder(of mac: String?) -> String { mac.flatMap { kept.string(forKey: Self.key($0)) } ?? "" }

    public func keep(_ folder: String, of mac: String?) { if let mac { kept.set(folder, forKey: Self.key(mac)) } }

    /// The Mac was removed.
    public func forget(_ mac: String) { kept.removeObject(forKey: Self.key(mac)) }

    /// The one folder kept before goes to `current`, the Mac the app first opens on after the update, and is then gone.
    public func adopt(_ current: String?) {
        guard let old = kept.string(forKey: Self.before) else { return }
        if let current, kept.string(forKey: Self.key(current)) == nil { kept.set(old, forKey: Self.key(current)) }
        kept.removeObject(forKey: Self.before)
    }
}
