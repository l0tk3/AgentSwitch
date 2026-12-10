import Foundation

/// A room carried to another node (user #328, #330; daemon rooms/carry.ts): what its archive is called, and what an
/// import or a move came to, in a sentence.
public enum RoomCarry {
    /// `<name>.agentswitch-room.zip`, as the service names it: what a file name may not hold made a space.
    public static func archiveName(_ room: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let clean = String(room.unicodeScalars.map { bad.contains($0) ? " " : Character($0) })
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "\(clean.isEmpty ? "room" : String(clean.prefix(80))).agentswitch-room.zip"
    }

    /// What an import made. `at`: the node it was moved to; nil: imported here from a file.
    public static func imported(_ done: DaemonClient.RoomImported, at node: String?) -> String {
        var out = node.map { "已搬到 \($0)：新群“\(done.room.name)”" } ?? "已导入为新群“\(done.room.name)”"
        if done.files > 0 { out += "，带了 \(done.files) 个文件" }
        out += "。"
        if done.missing > 0 { out += "有 \(done.missing) 个附件在原节点上已经不在了。" }
        out += "原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个\(node == nil ? "这个节点" : "那个节点")上的会话。"
        if node != nil { out += "这里的群保持原样。" }
        return out
    }
}
