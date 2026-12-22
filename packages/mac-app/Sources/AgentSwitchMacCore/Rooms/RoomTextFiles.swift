import Foundation

/// The files a message names in its words (docs/chatroom-v0.md §9.3; user #934: session 在群里发的图我都看不到), shown
/// under it as the files it came with are: a picture by its path anywhere in the text — whole (`/Users/…/shot.png`),
/// or from the folder its writer works in (`shots/a.png`) — and any file a Markdown link or image points at
/// (`![](out/chart.png)`, `[报告](docs/report.pdf)`). Another file only named in the text stays text (an agent's report
/// names many). The Mac gives each through the room's route when it is under a member's folder (or came with a
/// message). The iPhone's `RoomTextFiles` and Android's are the same rules.
public enum RoomTextFiles {
    /// The most a message's words add.
    public static let limit = 8
    public static let pictureKinds: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"]

    /// What splits words around a path: spaces, quotes, brackets, and the CJK punctuation a path stands next to.
    private static let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`'\"()（）「」『』【】<>，。、；：！？,;|*"))
    private static let link = try! NSRegularExpression(pattern: #"!?\[[^\]\n]*\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"\n]*")?\s*\)"#)

    /// The whole paths `text` names, in the order they stand, each once; `cwd`: the folder its writer works in (nil:
    /// only whole paths are read).
    public static func paths(in text: String, cwd: String?) -> [String] {
        var out: [String] = []
        func add(_ raw: String, any: Bool) {
            guard out.count < limit, let path = resolved(raw, cwd: cwd), any || isPicture(path), !out.contains(path) else { return }
            out.append(path)
        }
        let ns = text as NSString
        var rest = text
        for m in link.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            add(ns.substring(with: m.range(at: 1)), any: true)
            rest = rest.replacingOccurrences(of: ns.substring(with: m.range), with: " ")
        }
        for word in rest.components(separatedBy: separators) {
            var w = Substring(word)
            while let last = w.last, ".,!?:".contains(last) { w = w.dropLast() }
            if w.contains(".") { add(String(w), any: false) }
        }
        return out
    }

    /// The files `message` shows under it: those it came with, then those its words name from where its writer works.
    public static func shown(by message: RoomMessage, in room: Room) -> [String] {
        guard !message.deleted else { return [] }
        return message.files + paths(in: message.text, cwd: room.seat(message.from)?.card?.cwd).filter { !message.files.contains($0) }
    }

    /// The pictures `messages` show, in the order they stand, each once with the message that showed it first: what
    /// the viewer pages through (review #4212: one named in the words was left out, or came last with nobody's name).
    public static func pictures(shownBy messages: [RoomMessage], in room: Room) -> [(path: String, message: RoomMessage)] {
        var seen: Set<String> = []
        return messages.flatMap { message in
            shown(by: message, in: room).filter { isPicture($0) && seen.insert($0).inserted }.map { ($0, message) }
        }
    }

    public static func isPicture(_ path: String) -> Bool { pictureKinds.contains((path as NSString).pathExtension.lowercased()) }

    /// `raw` as a whole path: as it is, or under `cwd`; nil for an address, `~`, or what does not look like a path.
    static func resolved(_ raw: String, cwd: String?) -> String? {
        var p = raw
        if p.hasPrefix("file://") { p = String(p.dropFirst(7)) }
        p = p.removingPercentEncoding ?? p
        guard !p.isEmpty, !p.contains("://"), !p.hasPrefix("~"), !p.hasPrefix("#"), !p.hasPrefix("mailto:"), !p.hasPrefix("@"),
              p.rangeOfCharacter(from: CharacterSet(charactersIn: "\0\n\r")) == nil, (p as NSString).pathExtension.count > 0 else { return nil }
        if !p.hasPrefix("/") {
            guard let cwd, cwd.hasPrefix("/") else { return nil }
            p = cwd + "/" + p
        }
        var parts: [Substring] = []
        for part in p.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { if parts.isEmpty { return nil }; parts.removeLast(); continue }
            parts.append(part)
        }
        guard !parts.isEmpty else { return nil }
        return "/" + parts.joined(separator: "/")
    }
}
