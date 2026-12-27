import Foundation
import XCTest

/// Regression guard (`#6196`, `#6205`): every optional-backed `.confirmationDialog` or `.alert` (`!= nil`) in
/// `packages/ios-app/App/Sources/` MUST pass `presenting:` so SwiftUI supplies the confirmed value to action/message
/// closures before resetting the optional state to `nil`.
final class DialogPresentingTests: XCTestCase {
    private static let appSources: [(String, String)] = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AgentSwitchKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // packages/ios-app
            .appendingPathComponent("App/Sources", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let rel = url.path.replacingOccurrences(of: root.path + "/", with: "")
                out.append((rel, text))
            }
        }
        return out.sorted { $0.0 < $1.0 }
    }()

    func testOptionalDialogsAndAlertsPassPresenting() throws {
        XCTAssertFalse(Self.appSources.isEmpty, "Expected iOS App/Sources Swift files")
        let callRegex = try NSRegularExpression(pattern: #"\.(?:confirmationDialog|alert)\("#)
        var missing: [String] = []
        for (path, text) in Self.appSources {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let code = lines.map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : String($0) }.joined(separator: "\n")
            let ns = code as NSString
            let matches = callRegex.matches(in: code, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let openIdx = match.range.location + match.range.length - 1
                var depth = 0
                var idx = openIdx
                while idx < ns.length {
                    let ch = ns.character(at: idx)
                    if ch == 40 { depth += 1 } // '('
                    else if ch == 41 { // ')'
                        depth -= 1
                        if depth == 0 { break }
                    }
                    idx += 1
                }
                guard depth == 0 else { continue }
                let header = ns.substring(with: NSRange(location: openIdx, length: idx - openIdx + 1))
                if header.contains("!= nil") && !header.contains("presenting:") {
                    let lineNum = ns.substring(to: match.range.location).split(separator: "\n", omittingEmptySubsequences: false).count
                    missing.append("\(path):\(lineNum)")
                }
            }
        }
        XCTAssertEqual(missing, [], "Optional-backed .confirmationDialog/.alert must pass `presenting:` so action/message closures receive the confirmed value (#6196, #6205)")
    }
}
