import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// Terminal attachment cache & reuse wire protocol (`#5378`):
/// bounded cache isolated by `(baseURL, nodePrefix, terminalId)` (pictures by `sha256+ext`, non-pictures by
/// `sha256+nfcName`), backward-compatible with older daemons, and single-retry `409 attachment-missing` fallback
/// uploading only missing items while preserving already-staged uploads.
final class TerminalAttachmentCacheTests: XCTestCase {
    private final class SequencedTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: (URLRequest, Int) -> (Int, String)
        private(set) var requests: [URLRequest] = []

        init(_ handler: @escaping (URLRequest, Int) -> (Int, String)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let index = lock.withLock { () -> Int in
                let i = requests.count
                requests.append(request)
                return i
            }
            let (status, body) = handler(request, index)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func json(_ request: URLRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: - Cache key, isolation, and LRU bounds

    func testSHA256HexAndPictureVsFileKeyRulesAndScopeIsolation() {
        // Known SHA-256 of "hello"
        let hello = Data("hello".utf8)
        let sha = TerminalAttachmentCache.sha256Hex(hello)
        XCTAssertEqual(sha, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")

        let cache = TerminalAttachmentCache(maxEntries: 16)
        let localT1 = TerminalAttachmentCache.Scope(baseURL: "http://127.0.0.1:4711", nodePrefix: "", terminalId: "t1")
        let localT2 = TerminalAttachmentCache.Scope(baseURL: "http://127.0.0.1:4711", nodePrefix: "", terminalId: "t2")
        let remoteA = TerminalAttachmentCache.Scope(baseURL: "http://127.0.0.1:4711", nodePrefix: "/nodes/mini", terminalId: "t1")
        let otherPort = TerminalAttachmentCache.Scope(baseURL: "http://127.0.0.1:4712", nodePrefix: "/nodes/mini", terminalId: "t1")

        // Pictures match by (sha256, lowercase ext) regardless of basename.
        cache.store(scope: remoteA, originalName: "pasted.png", sha256: sha, remoteName: "pasted.png")
        XCTAssertEqual(cache.lookup(scope: remoteA, name: "Screenshot 2026.PNG", sha256: sha),
                       TerminalReusedAttachment(name: "pasted.png", sha256: sha))
        // Different extension does not match.
        XCTAssertNil(cache.lookup(scope: remoteA, name: "pasted.jpg", sha256: sha))
        // Other scopes (local, different terminal, different port) are isolated.
        XCTAssertNil(cache.lookup(scope: localT1, name: "pasted.png", sha256: sha))
        XCTAssertNil(cache.lookup(scope: localT2, name: "pasted.png", sha256: sha))
        XCTAssertNil(cache.lookup(scope: otherPort, name: "pasted.png", sha256: sha))

        // Non-pictures match by (sha256, NFC basename): distinct filenames with identical bytes do NOT collide (#1731).
        let nfc = "caf\u{00E9}.md"
        let nfd = "cafe\u{0301}.md"
        XCTAssertNotEqual(Array(nfc.utf8), Array(nfd.utf8))
        cache.store(scope: remoteA, originalName: nfd, sha256: sha, remoteName: "caf\u{00E9}-2.md")
        XCTAssertEqual(cache.lookup(scope: remoteA, name: nfc, sha256: sha),
                       TerminalReusedAttachment(name: "caf\u{00E9}-2.md", sha256: sha))
        XCTAssertNil(cache.lookup(scope: remoteA, name: "other.md", sha256: sha))
        // Dotfile `.png` has no extension and is treated as non-picture.
        cache.store(scope: remoteA, originalName: ".png", sha256: sha, remoteName: "file")
        XCTAssertEqual(cache.lookup(scope: remoteA, name: "pic.png", sha256: sha), TerminalReusedAttachment(name: "pasted.png", sha256: sha))
        XCTAssertEqual(cache.lookup(scope: remoteA, name: ".png", sha256: sha), TerminalReusedAttachment(name: "file", sha256: sha))
    }

    func testCacheEvictsLeastRecentlyUsedEntryBeyondCapacity() {
        let cache = TerminalAttachmentCache(maxEntries: 2)
        let scope = TerminalAttachmentCache.Scope(baseURL: "http://127.0.0.1:4711", nodePrefix: "/nodes/n1", terminalId: "t1")
        let h1 = TerminalAttachmentCache.sha256Hex(Data("1".utf8))
        let h2 = TerminalAttachmentCache.sha256Hex(Data("2".utf8))
        let h3 = TerminalAttachmentCache.sha256Hex(Data("3".utf8))

        cache.store(scope: scope, originalName: "a.txt", sha256: h1, remoteName: "a.txt")
        cache.store(scope: scope, originalName: "b.txt", sha256: h2, remoteName: "b.txt")
        // Touch a.txt so b.txt becomes LRU.
        XCTAssertNotNil(cache.lookup(scope: scope, name: "a.txt", sha256: h1))
        cache.store(scope: scope, originalName: "c.txt", sha256: h3, remoteName: "c.txt")

        XCTAssertEqual(cache.count, 2)
        XCTAssertNotNil(cache.lookup(scope: scope, name: "a.txt", sha256: h1))
        XCTAssertNil(cache.lookup(scope: scope, name: "b.txt", sha256: h2))
        XCTAssertNotNil(cache.lookup(scope: scope, name: "c.txt", sha256: h3))
    }

    // MARK: - POST /terminals/:id/input reuse, legacy compat, and 409 retry

    func testInputReuseSkipsUploadAndStoresDaemonReturnedName() async throws {
        let cache = TerminalAttachmentCache()
        let file = DispatchUploadFile(name: "notes.md", type: "text/markdown", data: Data("same bytes".utf8))
        let sha = TerminalAttachmentCache.sha256Hex(file.data)

        let transport = SequencedTransport { req, _ in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("POST", "/nodes/mini/uploads"):
                return (200, #"{"files":[{"id":"up-1","name":"notes.md","size":10,"type":"text/markdown"}]}"#)
            case ("POST", "/nodes/mini/terminals/t1/input"):
                return (200, #"{"ok":true,"sealed":0,"attached":1,"files":[{"token":"[File #1]","name":"notes-2.md","path":"/tmp/t1/notes-2.md","size":10}]}"#)
            default:
                XCTFail("unexpected request: \(req.httpMethod ?? "") \(req.url!.path)")
                return (500, "{}")
            }
        }
        let client = DaemonClient(port: 4711, transport: transport).onNode("mini")

        // 1st send: cache miss -> /uploads + /input with {token, upload}; daemon echoes remote name `notes-2.md`.
        try await client.typeIntoTerminalWithReuse(
            id: "t1",
            text: "check [File #1]",
            uploadFiles: [TerminalUploadAttachment(token: "[File #1]", file: file)],
            cache: cache
        )

        // 2nd send: cache hit -> ZERO /uploads, sends mutually exclusive {token, reused: {name: "notes-2.md", sha256}}.
        try await client.typeIntoTerminalWithReuse(
            id: "t1",
            text: "again [File #1]",
            uploadFiles: [TerminalUploadAttachment(token: "[File #1]", file: file)],
            cache: cache
        )

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /nodes/mini/uploads",
            "POST /nodes/mini/terminals/t1/input",
            "POST /nodes/mini/terminals/t1/input",
        ])

        let firstInput = try json(transport.requests[1])
        let firstAttachments = try XCTUnwrap(firstInput["attachments"] as? [[String: Any]])
        XCTAssertEqual(firstAttachments.count, 1)
        XCTAssertEqual(Set(firstAttachments[0].keys), ["token", "upload"])
        XCTAssertEqual(firstAttachments[0]["upload"] as? String, "up-1")

        let secondInput = try json(transport.requests[2])
        let secondAttachments = try XCTUnwrap(secondInput["attachments"] as? [[String: Any]])
        XCTAssertEqual(secondAttachments.count, 1)
        XCTAssertEqual(Set(secondAttachments[0].keys), ["token", "reused"])
        let reused = try XCTUnwrap(secondAttachments[0]["reused"] as? [String: String])
        XCTAssertEqual(reused, ["name": "notes-2.md", "sha256": sha])
    }

    func testInputDoesNotCacheWhenLegacyDaemonOmitsFiles() async throws {
        let cache = TerminalAttachmentCache()
        let file = DispatchUploadFile(name: "doc.txt", type: "text/plain", data: Data("legacy".utf8))
        var uploadSeq = 0

        let transport = SequencedTransport { req, _ in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("POST", "/nodes/old/uploads"):
                uploadSeq += 1
                return (200, #"{"files":[{"id":"u-\#(uploadSeq)","name":"doc.txt","size":6,"type":"text/plain"}]}"#)
            case ("POST", "/nodes/old/terminals/t1/input"):
                // Older daemon response: no `files` array.
                return (200, #"{"ok":true,"sealed":0,"attached":1}"#)
            default:
                XCTFail("unexpected request")
                return (500, "{}")
            }
        }
        let client = DaemonClient(port: 4711, transport: transport).onNode("old")

        try await client.typeIntoTerminalWithReuse(id: "t1", text: "[File #1]", uploadFiles: [.init(token: "[File #1]", file: file)], cache: cache)
        XCTAssertEqual(cache.count, 0)
        try await client.typeIntoTerminalWithReuse(id: "t1", text: "[File #1]", uploadFiles: [.init(token: "[File #1]", file: file)], cache: cache)

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /nodes/old/uploads",
            "POST /nodes/old/terminals/t1/input",
            "POST /nodes/old/uploads",
            "POST /nodes/old/terminals/t1/input",
        ])
    }

    func testInput409MissingUploadsOnlyMissingTokenPreservingStagedAndRetriesOnce() async throws {
        let cache = TerminalAttachmentCache()
        let f1 = DispatchUploadFile(name: "cached-gone.md", type: "text/markdown", data: Data("gone".utf8))
        let f2 = DispatchUploadFile(name: "cached-still.md", type: "text/markdown", data: Data("still".utf8))
        let f3 = DispatchUploadFile(name: "fresh.md", type: "text/markdown", data: Data("fresh".utf8))
        let sha1 = TerminalAttachmentCache.sha256Hex(f1.data)
        let sha2 = TerminalAttachmentCache.sha256Hex(f2.data)

        let transport = SequencedTransport { req, _ in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("POST", "/nodes/mini/uploads"):
                let bodyText = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
                if bodyText.contains("fresh.md") {
                    return (200, #"{"files":[{"id":"staged-fresh","name":"fresh.md","size":5,"type":"text/markdown"}]}"#)
                }
                if bodyText.contains("cached-gone.md") {
                    return (200, #"{"files":[{"id":"staged-reupload","name":"cached-gone.md","size":4,"type":"text/markdown"}]}"#)
                }
                XCTFail("unexpected upload payload: \(bodyText)")
                return (500, "{}")
            case ("POST", "/nodes/mini/terminals/t1/input"):
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let atts = (body["attachments"] as? [[String: Any]]) ?? []
                if atts.contains(where: { ($0["token"] as? String) == "[File #2]" && $0["reused"] != nil }) {
                    return (409, #"{"error":"attachment missing","code":"attachment-missing","tokens":["[File #2]"]}"#)
                }
                return (200, #"{"ok":true,"sealed":0,"attached":4,"files":[{"token":"[File #2]","name":"cached-gone.md","path":"/tmp/t1/cached-gone.md","size":4},{"token":"[File #3]","name":"cached-still.md","path":"/tmp/t1/cached-still.md","size":5},{"token":"[File #4]","name":"fresh.md","path":"/tmp/t1/fresh.md","size":5}]}"#)
            default:
                XCTFail("unexpected request")
                return (500, "{}")
            }
        }
        let client = DaemonClient(port: 4711, transport: transport).onNode("mini")
        let scope = TerminalAttachmentCache.Scope(client: client, terminalId: "t1")
        cache.store(scope: scope, originalName: f1.name, sha256: sha1, remoteName: f1.name)
        cache.store(scope: scope, originalName: f2.name, sha256: sha2, remoteName: f2.name)

        try await client.typeIntoTerminalWithReuse(
            id: "t1",
            text: "[File #1] [File #2] [File #3] [File #4]",
            pathFiles: [TerminalReplyFile(token: "[File #1]", path: "/remote/existing.txt")],
            uploadFiles: [
                .init(token: "[File #2]", file: f1),
                .init(token: "[File #3]", file: f2),
                .init(token: "[File #4]", file: f3),
            ],
            cache: cache
        )

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /nodes/mini/uploads",            // only fresh.md uploaded initially
            "POST /nodes/mini/terminals/t1/input", // returns 409 missing [File #2]
            "POST /nodes/mini/uploads",            // only cached-gone.md re-uploaded; staged-fresh preserved
            "POST /nodes/mini/terminals/t1/input", // retry succeeds
        ])

        let retryBody = try json(transport.requests[3])
        let retryAtts = try XCTUnwrap(retryBody["attachments"] as? [[String: Any]])
        XCTAssertEqual(retryAtts.count, 4)
        XCTAssertEqual(retryAtts[0]["path"] as? String, "/remote/existing.txt")
        XCTAssertEqual(retryAtts[1]["upload"] as? String, "staged-reupload")
        XCTAssertEqual((retryAtts[2]["reused"] as? [String: String])?["name"], "cached-still.md")
        XCTAssertEqual(retryAtts[3]["upload"] as? String, "staged-fresh")
        XCTAssertNotNil(cache.lookup(scope: scope, name: f3.name, sha256: TerminalAttachmentCache.sha256Hex(f3.data)))
    }

    func testInput409NonAttachmentDoesNotRetryAndDouble409StopsAfterOneRetry() async throws {
        let cache = TerminalAttachmentCache()
        let file = DispatchUploadFile(name: "a.md", type: "text/markdown", data: Data("a".utf8))
        let sha = TerminalAttachmentCache.sha256Hex(file.data)

        // 1. Non-attachment 409 (e.g. `choices`) must NOT retry.
        let choicesTransport = SequencedTransport { req, _ in
            if req.url!.path.hasSuffix("/input") {
                return (409, #"{"error":"等待选择","code":"choices"}"#)
            }
            XCTFail("should not upload on cache hit + choices 409")
            return (500, "{}")
        }
        let choicesClient = DaemonClient(port: 4711, transport: choicesTransport).onNode("mini")
        let scope = TerminalAttachmentCache.Scope(client: choicesClient, terminalId: "t1")
        cache.store(scope: scope, originalName: file.name, sha256: sha, remoteName: file.name)

        do {
            try await choicesClient.typeIntoTerminalWithReuse(id: "t1", text: "[File #1]", uploadFiles: [.init(token: "[File #1]", file: file)], cache: cache)
            XCTFail("expected 409 error")
        } catch let DaemonError.http(status: status, message: msg) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(msg, "等待选择")
        }
        XCTAssertEqual(choicesTransport.requests.count, 1)
        // Cache entry stays intact for unrelated 409.
        XCTAssertNotNil(cache.lookup(scope: scope, name: file.name, sha256: sha))

        // 2. Repeated 409 attachment-missing stops after a single retry and surfaces HTTP 409.
        let double409Transport = SequencedTransport { req, _ in
            if req.url!.path.hasSuffix("/uploads") {
                return (200, #"{"files":[{"id":"u-retry","name":"a.md","size":1,"type":"text/markdown"}]}"#)
            }
            return (409, #"{"error":"still missing","code":"attachment-missing","tokens":["[File #1]"]}"#)
        }
        let doubleClient = DaemonClient(port: 4711, transport: double409Transport).onNode("mini")
        do {
            try await doubleClient.typeIntoTerminalWithReuse(id: "t1", text: "[File #1]", uploadFiles: [.init(token: "[File #1]", file: file)], cache: cache)
            XCTFail("expected 409 after single retry")
        } catch let DaemonError.http(status: status, message: msg) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(msg, "still missing")
        }
        XCTAssertEqual(double409Transport.requests.count, 3) // input(409) -> upload -> input(409)
        XCTAssertNil(cache.lookup(scope: scope, name: file.name, sha256: sha))
    }

    // MARK: - POST /terminals/:id/attach reuse, legacy compat, and 409 retry

    func testAttachUsesLegacyUploadsOnMissAndItemsReusedOnHitAndRespectsReusableFlag() async throws {
        let cache = TerminalAttachmentCache()
        let img = DispatchUploadFile(name: "shot.png", type: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        let sameImgDifferentName = DispatchUploadFile(name: "pasted-2026.PNG", type: "image/png", data: img.data)
        let sha = TerminalAttachmentCache.sha256Hex(img.data)

        // New daemon: returns `reusable: true`
        let newTransport = SequencedTransport { req, _ in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("POST", "/nodes/mini/uploads"):
                return (200, #"{"files":[{"id":"up-img","name":"shot.png","size":4,"type":"image/png"}]}"#)
            case ("POST", "/nodes/mini/terminals/t9/attach"):
                return (200, #"{"files":[{"name":"shot.png","path":"/tmp/t9/shot.png","size":4}],"reusable":true}"#)
            default:
                XCTFail("unexpected request")
                return (500, "{}")
            }
        }
        let client = DaemonClient(port: 4711, transport: newTransport).onNode("mini")

        try await client.attachToTerminalWithReuse(id: "t9", files: [img], cache: cache)
        // Second paste of same PNG under a different name hits picture cache (sha256 + ext) -> ZERO /uploads!
        try await client.attachToTerminalWithReuse(id: "t9", files: [sameImgDifferentName], cache: cache)

        XCTAssertEqual(newTransport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /nodes/mini/uploads",
            "POST /nodes/mini/terminals/t9/attach",
            "POST /nodes/mini/terminals/t9/attach",
        ])

        let firstBody = try json(newTransport.requests[1])
        XCTAssertEqual(Set(firstBody.keys), ["uploads"], "all-miss attach must use legacy {uploads} shape for old daemons")
        XCTAssertEqual(firstBody["uploads"] as? [String], ["up-img"])

        let secondBody = try json(newTransport.requests[2])
        XCTAssertEqual(Set(secondBody.keys), ["items"])
        let items = try XCTUnwrap(secondBody["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(Set(items[0].keys), ["reused"])
        XCTAssertEqual(items[0]["reused"] as? [String: String], ["name": "shot.png", "sha256": sha])

        // Old daemon: omits `reusable` -> does NOT cache -> second send still uploads.
        let oldCache = TerminalAttachmentCache()
        let oldTransport = SequencedTransport { req, _ in
            if req.url!.path.hasSuffix("/uploads") {
                return (200, #"{"files":[{"id":"old-u","name":"shot.png","size":4,"type":"image/png"}]}"#)
            }
            return (200, #"{"files":[{"name":"shot.png","path":"/tmp/t9/shot.png","size":4}]}"#)
        }
        let oldClient = DaemonClient(port: 4711, transport: oldTransport).onNode("old")
        try await oldClient.attachToTerminalWithReuse(id: "t9", files: [img], cache: oldCache)
        XCTAssertEqual(oldCache.count, 0)
        try await oldClient.attachToTerminalWithReuse(id: "t9", files: [img], cache: oldCache)
        XCTAssertEqual(oldTransport.requests.count, 4)
    }

    func testAttach409MissingUploadsOnlyMissingIndexPreservingStagedAndRetriesOnce() async throws {
        let cache = TerminalAttachmentCache()
        let f0 = DispatchUploadFile(name: "gone.pdf", type: "application/pdf", data: Data("pdf0".utf8))
        let f1 = DispatchUploadFile(name: "fresh.txt", type: "text/plain", data: Data("txt1".utf8))
        let f2 = DispatchUploadFile(name: "kept.md", type: "text/markdown", data: Data("md2".utf8))

        let transport = SequencedTransport { req, _ in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("POST", "/nodes/mini/uploads"):
                let bodyText = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
                if bodyText.contains("fresh.txt") {
                    return (200, #"{"files":[{"id":"staged-1","name":"fresh.txt","size":4,"type":"text/plain"}]}"#)
                }
                if bodyText.contains("gone.pdf") {
                    return (200, #"{"files":[{"id":"reup-0","name":"gone.pdf","size":4,"type":"application/pdf"}]}"#)
                }
                XCTFail("unexpected upload: \(bodyText)")
                return (500, "{}")
            case ("POST", "/nodes/mini/terminals/t2/attach"):
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let items = (body["items"] as? [[String: Any]]) ?? []
                if items.first?["reused"] != nil {
                    return (409, #"{"error":"missing","code":"attachment-missing","indices":[0]}"#)
                }
                return (200, #"{"files":[{"name":"gone.pdf","path":"/tmp/t2/gone.pdf","size":4},{"name":"fresh.txt","path":"/tmp/t2/fresh.txt","size":4},{"name":"kept.md","path":"/tmp/t2/kept.md","size":3}],"reusable":true}"#)
            default:
                XCTFail("unexpected request")
                return (500, "{}")
            }
        }
        let client = DaemonClient(port: 4711, transport: transport).onNode("mini")
        let scope = TerminalAttachmentCache.Scope(client: client, terminalId: "t2")
        cache.store(scope: scope, originalName: f0.name, sha256: TerminalAttachmentCache.sha256Hex(f0.data), remoteName: f0.name)
        cache.store(scope: scope, originalName: f2.name, sha256: TerminalAttachmentCache.sha256Hex(f2.data), remoteName: f2.name)

        let prepared = try await client.prepareTerminalAttachments(id: "t2", files: [f0, f1, f2], cache: cache)
        try await client.finishTerminalAttach(id: "t2", prepared: prepared, cache: cache)

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /nodes/mini/uploads",            // only fresh.txt uploaded
            "POST /nodes/mini/terminals/t2/attach", // 409 missing index 0
            "POST /nodes/mini/uploads",            // only gone.pdf re-uploaded
            "POST /nodes/mini/terminals/t2/attach", // retry succeeds
        ])

        let retryBody = try json(transport.requests[3])
        let retryItems = try XCTUnwrap(retryBody["items"] as? [[String: Any]])
        XCTAssertEqual(retryItems.count, 3)
        XCTAssertEqual(retryItems[0]["upload"] as? String, "reup-0")
        XCTAssertEqual(retryItems[1]["upload"] as? String, "staged-1")
        XCTAssertEqual((retryItems[2]["reused"] as? [String: String])?["name"], "kept.md")
        XCTAssertNotNil(cache.lookup(scope: scope, name: f1.name, sha256: TerminalAttachmentCache.sha256Hex(f1.data)))
    }

    func testAttach409NonAttachmentDoesNotRetryAndDouble409StopsAfterOneRetry() async throws {
        let cache = TerminalAttachmentCache()
        let f0 = DispatchUploadFile(name: "doc.md", type: "text/markdown", data: Data("doc".utf8))
        let sha = TerminalAttachmentCache.sha256Hex(f0.data)

        // 1. Non-attachment 409 (terminal exited) must NOT retry and keeps cache untouched.
        let exitedTransport = SequencedTransport { _, _ in (409, #"{"error":"terminal t2 has ended"}"#) }
        let exitedClient = DaemonClient(port: 4711, transport: exitedTransport).onNode("mini")
        let scope = TerminalAttachmentCache.Scope(client: exitedClient, terminalId: "t2")
        cache.store(scope: scope, originalName: f0.name, sha256: sha, remoteName: f0.name)

        do {
            try await exitedClient.attachToTerminalWithReuse(id: "t2", files: [f0], cache: cache)
            XCTFail("expected 409")
        } catch let DaemonError.http(status: status, message: msg) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(msg, "terminal t2 has ended")
        }
        XCTAssertEqual(exitedTransport.requests.count, 1)
        XCTAssertNotNil(cache.lookup(scope: scope, name: f0.name, sha256: sha))

        // 2. Repeated 409 attachment-missing stops after one retry and evicts cache.
        let doubleTransport = SequencedTransport { req, _ in
            if req.url!.path.hasSuffix("/uploads") {
                return (200, #"{"files":[{"id":"u-retry","name":"doc.md","size":3,"type":"text/markdown"}]}"#)
            }
            return (409, #"{"error":"still gone","code":"attachment-missing","indices":[0]}"#)
        }
        let doubleClient = DaemonClient(port: 4711, transport: doubleTransport).onNode("mini")
        do {
            try await doubleClient.attachToTerminalWithReuse(id: "t2", files: [f0], cache: cache)
            XCTFail("expected 409 after single retry")
        } catch let DaemonError.http(status: status, message: msg) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(msg, "still gone")
        }
        XCTAssertEqual(doubleTransport.requests.count, 3) // attach(409) -> upload -> attach(409)
        XCTAssertNil(cache.lookup(scope: scope, name: f0.name, sha256: sha))
    }
}
