#if DEBUG
import AgentSwitchKit
import Foundation

/// The sample screens' password book (`-uiDemo YES -uiDemoScreen passwords|password|passwordshown|passwordedit`):
/// made up, nothing of a real book.
enum DemoPasswords {
    static let entries: [PasswordEntry] = [
        PasswordEntry(id: "p1", name: "Example", sites: ["example.com", "login.example.com"], account: "demo@example.com", tags: ["work"],
                      updatedAt: 0, hasTotp: true, hasNote: true, length: 20),
        PasswordEntry(id: "p2", name: "Example Cloud", sites: ["cloud.example.com"], account: "ops@example.com", tags: ["work", "ops"],
                      updatedAt: 0, hasTotp: false, hasNote: false, length: 16),
        PasswordEntry(id: "p3", name: "Example Mail", sites: ["mail.example.com"], account: "demo@example.com", tags: [],
                      updatedAt: 0, hasTotp: true, hasNote: false, length: 18),
        PasswordEntry(id: "p4", name: "Example Shop", sites: ["shop.example.com"], account: "demo", tags: ["home"],
                      updatedAt: 0, hasTotp: false, hasNote: false, length: 24),
    ]

    static let secret = PasswordSecret(password: "Demo-x7#Kq2-Vn9!pLm4", note: "恢复码：DEMO-0000-0000", totp: .init(code: "482193", left: 17))

    private static var screen: String? { DemoRooms.isDemo ? UserDefaults.standard.string(forKey: "uiDemoScreen") : nil }
    /// `passwordshown`: the entry's page with all of it shown.
    static var shownOnOpen: PasswordSecret? { screen == "passwordshown" ? secret : nil }
    /// `passwordedit`: its form open.
    static var editOnOpen: Bool { screen == "passwordedit" }
}
#endif
