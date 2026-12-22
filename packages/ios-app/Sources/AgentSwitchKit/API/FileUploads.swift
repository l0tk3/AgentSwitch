import Foundation
import Observation

/// Where an upload goes: the files of the Mac in use when it was picked, and whether that Mac still is.
@MainActor
public struct UploadTarget {
    public let files: any MacFileSource
    private let now: @MainActor () -> Bool

    public init(_ call: MacCall) {
        files = call.api
        now = { call.isNow }
    }

    /// A source there is only one of (the sample screens').
    public init(only files: any MacFileSource) {
        self.files = files
        now = { true }
    }

    public var isNow: Bool { now() }
}

/// Files on their way to the Mac (docs/files-v0.md §12.8), one at a time, in the order picked. Each goes to the Mac it
/// was picked for or nowhere (lead #4491, #4494): looked at again right before it is sent, and all let go once another
/// is chosen (`anotherMac`) — its folder there, and the answer about a name taken there, are nothing on the next.
@MainActor
@Observable
public final class FileUploads {
    public struct Upload: Identifiable {
        public let id = UUID()
        public let name: String
        public let size: Int64
        public let dir: String
        /// The copy on this phone it is read from (gone once it has landed or is let go).
        let file: URL
        let target: UploadTarget
        var conflict: UploadConflict = .fail
        public internal(set) var progress: Double = 0
        public internal(set) var state: State = .waiting

        public enum State: Equatable, Sendable {
            case waiting
            /// Its name is taken there: asked about first.
            case asking
            case sending
            case failed(String)
        }

        public var path: String { MacPath.join(dir, name) }
    }

    public private(set) var uploads: [Upload] = []
    /// The Mac's name, for what a failed upload says.
    @ObservationIgnored public var macName = "Mac"
    /// One landed, at this path.
    @ObservationIgnored public var landed: @MainActor (String) -> Void = { _ in }
    /// Around each one: the system asked for the time to finish it, given back by what this returns.
    @ObservationIgnored public var began: @MainActor (_ name: String) -> (@MainActor () -> Void) = { _ in {} }
    @ObservationIgnored private var sending: (id: UUID, task: Task<MacUploaded, Error>)?
    @ObservationIgnored private var pumping = false
    /// Moved on by `anotherMac`: a pump begun before it is done.
    @ObservationIgnored private var round = 0

    public init() {}

    /// `files` (copies on this phone) into `dir` on the Mac they were picked for. A name taken there (`taken`) waits to
    /// be asked about: its uploads' ids come back, for one question about all of them. A file over the limit is not
    /// sent; none is, where that Mac is not the one in use any more.
    public func send(_ files: [URL], to dir: String, taken: Set<String>, on target: UploadTarget) -> [UUID] {
        guard target.isNow else { files.forEach(Self.remove); return [] }
        var asking: [UUID] = []
        for file in files {
            let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            var up = Upload(name: file.lastPathComponent, size: size, dir: dir, file: file, target: target)
            if size > AgentSwitchAPI.maxFileShare {
                up.state = .failed("文件超过 200 MB，未上传。")
            } else if taken.contains(where: { $0.caseInsensitiveCompare(up.name) == .orderedSame }) {
                up.state = .asking
                asking.append(up.id)
            }
            uploads.append(up)
        }
        pump()
        return asking
    }

    /// The answer about names taken: `Keep Both`, `Replace`, or nil for `Stop` (those are let go, the others go on).
    public func answer(_ ids: [UUID], _ conflict: UploadConflict?) {
        for id in ids {
            guard let at = uploads.firstIndex(where: { $0.id == id }) else { continue }
            if let conflict { uploads[at].conflict = conflict; uploads[at].state = .waiting } else { drop(at) }
        }
        pump()
    }

    /// `×` on one: stopped if it is going, let go either way.
    public func stop(_ id: UUID) {
        if sending?.id == id { sending?.task.cancel() }
        if let at = uploads.firstIndex(where: { $0.id == id }) { drop(at) }
    }

    public func retry(_ id: UUID) {
        guard let at = uploads.firstIndex(where: { $0.id == id }) else { return }
        uploads[at].state = .waiting
        uploads[at].progress = 0
        pump()
    }

    /// Another Mac chosen: everything let go, the one being sent given up. How many had not landed — one that had
    /// failed was told of already, and is not counted.
    public func anotherMac() -> Int {
        round += 1
        let left = uploads.filter { if case .failed = $0.state { return false } else { return true } }.count
        sending?.task.cancel()
        sending = nil
        pumping = false
        while !uploads.isEmpty { drop(uploads.count - 1) }
        return left
    }

    private func drop(_ at: Int) {
        Self.remove(uploads[at].file)
        uploads.remove(at: at)
    }

    /// The copy, in a folder of its own.
    private static func remove(_ file: URL) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// One at a time, while any waits.
    private func pump() {
        guard !pumping else { return }
        pumping = true
        let round = round
        Task {
            defer { if round == self.round { pumping = false } }
            while round == self.round, let next = uploads.first(where: { $0.state == .waiting }) {
                // Another Mac in use: nothing goes, to it or to the one before (`anotherMac` lets go of the rest).
                guard next.target.isNow else { break }
                let id = next.id
                set(id) { $0.state = .sending; $0.progress = 0 }
                let ended = began(next.name)
                defer { ended() }
                let task = Task {
                    try await next.target.files.upload(next.file, to: next.path, conflict: next.conflict) { p in Task { @MainActor in self.set(id) { $0.progress = p } } }
                }
                sending = (id, task)
                let got = await task.result
                // Let go of meanwhile, with the Mac it was for.
                guard round == self.round else { return }
                sending = nil
                switch got {
                case .success(let there):
                    if let at = uploads.firstIndex(where: { $0.id == id }) { drop(at) }
                    landed(there.path)
                case .failure(let error):
                    // Stopped with `×`: already let go.
                    if error is CancellationError { continue }
                    if case APIError.transport = error, task.isCancelled {
                        if let at = uploads.firstIndex(where: { $0.id == id }) { drop(at) }
                    } else {
                        set(id) { $0.state = .failed(said(error, of: next)) }
                    }
                }
            }
        }
    }

    private func said(_ error: any Error, of upload: Upload) -> String {
        guard let refusal = (error as? FileChangeError)?.refusal else { return error.localizedDescription }
        switch refusal {
        case .exists: return "此位置已有“\(upload.name)”。"
        case .tooLarge: return "文件超过 200 MB，未上传。"
        default: return refusal.sentence(mac: macName)
        }
    }

    private func set(_ id: UUID, _ change: (inout Upload) -> Void) {
        guard let at = uploads.firstIndex(where: { $0.id == id }) else { return }
        change(&uploads[at])
    }
}
