import AgentSwitchKit
import AgentSwitchLive
import SwiftUI

@main
struct AgentSwitchApp: App {
    @State private var model = AgentSwitchApp.makeModel()

    init() {
        FileCache.clear()   // downloaded files are for looking at now, not kept on the phone
    }

    private static func makeModel() -> AppModel {
        #if DEBUG
        // Screens with sample data and no Mac: `-uiDemo YES`, optionally `-uiDemoScreen settings|onboarding|
        // mac|offline|offlinemac|sessions|transcript|terminals|terminal|terminalsealed|
        // terminalslash|terminalclose|terminalmenu|terminaldelete|terminalselect|terminaldeletemany|terminalsearch|terminalsmany|terminalquestion|terminallink|newterminal|newterminalbypass|
        // browser|browserpage|browsertook|browserfile|browserlocal|browserdenied|browsernew|browserclose|browserzoom|
        // browserzoomwatch|linkedpage|proxies|clash|clashservice|clashrules|clashcheck|clashnodes|clashtext|clashsource|
        // proxybrowser|proxyprofile|files|fileshome|filesopen|filespreview|filespreviewlong|filesimage|filesselect|fileschoose|filessensitive|
        // filesscoped|filessheet|filesreply|filesnew|filesnameerror|filestrash|filestrashbusy|filesselectbar|filesshare|filesupload|
        // filesclash|filesgone|transcriptfiles|terminalpath|rooms|room|roompaused|roomended|roomcarried|roomcarriedcard|roommembers|roomcard|roomavatar|roomavatarclassic|roomnew|roomadd|roomrounds|roomnotes|
        // roomdrawer|roomsearch|roomtask|roomattention|passwords|password|passwordshown|passwordedit`.
        if let hosts = UserDefaults.standard.string(forKey: "tlsProbe"), let pin = UserDefaults.standard.string(forKey: "tlsProbePin") {
            TLSProbe.run(hosts: hosts.split(separator: ",").map(String.init), pin: pin)
        }
        if UserDefaults.standard.bool(forKey: "uiDemo") {
            if UserDefaults.standard.string(forKey: "uiDemoScreen") == "onboarding" {
                return AppModel(store: nil, vault: MemoryTokenVault())
            }
            let screen = UserDefaults.standard.string(forKey: "uiDemoScreen")
            let model = AppModel.demo(offline: screen == "offline" || screen == "offlinemac")
            switch screen {
            case "settings", "mac", "offlinemac", "sessions", "transcript", "transcriptfiles",
                 "proxies", "clash", "clashservice", "clashrules", "clashcheck", "clashnodes", "clashtext", "clashsource", "clashsubscription", "clashallnodes", "proxybrowser", "proxyprofile", "profiles", "profile", "keyprofile",
                 "passwords", "passwordimport", "password", "passwordshown", "passwordedit": model.tab = .settings
            case "terminals", "terminalsconnecting", "terminalmenu", "terminalmenuprofile", "terminaldelete", "terminalselect", "terminaldeletemany", "terminalsearch", "terminalprofiles": model.tab = .terminals
            // A long tree read again as the Mac's is (TerminalsListProbe).
            case "terminalsmany": model.tab = .terminals; TerminalsListProbe.start(model)
            case "terminal", "terminalsealed", "terminalslash", "terminalclose", "terminalkeyboard", "terminalquestion", "terminallink", "terminalpath",
                 "simple", "simplebusy", "simpleretry", "simplecompact", "simpledaybreak", "simpledaybreakclash", "simpleidle", "simpleeffort", "simplepaste", "simplestep", "simplesuggest", "simplequestion", "simpleprompt", "simplechanges":
                model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
            case "newterminal", "newterminalbypass", "newterminalprofile", "newterminalfolder": model.tab = .terminals; model.openTerminalRequest = "new"
            // The Files tab (docs/files-v0.md §5) on the made-up disk (DemoFiles): its pages in FilesTab.demo.
            case "files", "filesopen", "filespreview", "filespreviewlong", "filesimage", "filesselect", "fileschoose", "filessensitive",
                 "filesnew", "filesnameerror", "filestrash", "filestrashbusy", "filesselectbar", "filesshare", "filesupload", "filesclash":
                model.tab = .terminals; model.filesShown = true; model.files.openRequest = DemoFiles.project
            case "fileshome", "filesscoped": model.tab = .terminals; model.filesShown = true; model.files.openRequest = DemoFiles.home
            // `Show in Files` for a session whose folder is gone: its nearest level still there (files-v0 §12.4).
            case "filesgone": model.tab = .terminals; model.filesShown = true; model.files.openRequest = "\(DemoFiles.project)/packages/gone"
            // `+` › Files on Mac over the terminal; the Mac's files in its reply box.
            case "filessheet": model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
            case "filesreply":
                // As the Files tab hands them over, to a reply begun before (kept as a draft is).
                model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
                ReplyDrafts.shared.text["a1b2c3d4"] = "对照一下 "
                model.files.handoff = .init(terminal: "a1b2c3d4", picks: [MacPick(path: "\(DemoFiles.project)/src/app.ts", isFolder: false),
                                                                          MacPick(path: "\(DemoFiles.project)/.env", isFolder: false, sensitive: true)])
            // Chat Room (docs/chatroom-v0.md): the list, a room, its members, a member's card, a new room.
            case "rooms", "roomnew", "roomattention": model.tab = .rooms
            case "room", "roompaused", "roomended", "roomcarried", "roomcarriedcard", "roomrounds", "roomnotes", "roomtasks", "roomtaskadd", "roomfiles", "roommembers", "roomcard", "roomavatar", "roomavatarclassic", "roomadd", "roomdrawer", "roomsearch", "roomtask", "roomattach", "roomtextfiles": model.tab = .rooms; model.openRoomRequest = DemoRooms.roomId
            case let s? where s.hasPrefix("browser"): model.tab = .browser; model.openBrowserRequest = DemoBrowser.openRequest(s)
            // A link tapped on a terminal's screen: its page over the terminal, `Done` back to it.
            case "linkedpage":
                model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
                model.linkedPage = DemoBrowser.list.tabs.first { $0.id == "vite" }
            default: break
            }
            return model
        }
        #endif
        return AppModel.live()
    }
    @State private var lock = AppLock()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(lock)
                .onOpenURL { open($0) }
                .task {
                    model.notifier.opened = { model.openTerminal($0) }
                    model.notifier.openedRoom = { room, task, seq, card in
                        model.openRoom(room, at: task == nil && seq == nil && card == nil ? nil : RoomRoute.Open(task: task, seq: seq, card: card))
                    }
                }
                #if DEBUG
                // Simulator has no camera: `simctl launch <dev> com.agentswitch.ios -pairLink 'agentswitch://pair?p=…'`.
                .task { if let link = UserDefaults.standard.string(forKey: "pairLink") { model.receivePairingLink(link) } }
                // Any link without the system's "Open in" prompt: `-openLink agentswitch://terminal/<id>`.
                .task { if let link = UserDefaults.standard.string(forKey: "openLink"), let url = URL(string: link) { open(url) } }
                // A sample Live Activity for looking at the island and the lock screen: `-liveDemo YES`.
                .task {
                    guard UserDefaults.standard.bool(forKey: "liveDemo") else { return }
                    let chat = UserDefaults.standard.string(forKey: "liveDemoChat")
                    await model.live.sync(chat == nil ? LiveDemo.state : LiveDemo.chat(message: chat == "message"), macName: "Mac mini")
                }
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: lock.lockIfEnabled(); model.inFront = false
            case .active: model.inFront = true; model.resume()
            default: model.inFront = false
            }
        }
    }

    /// A Live Activity's agentswitch://terminal/<id> opens that terminal; an agentswitch://pair link opens pairing, the
    /// same as a scanned QR code.
    private func open(_ url: URL) {
        if let id = LiveLink.terminalId(from: url) {
            model.openTerminal(id)
        } else if let id = LiveLink.roomId(from: url) {
            model.openRoom(id)
        } else if LiveLink.isRooms(url) {
            model.sheet = nil
            model.tab = .rooms
        } else {
            model.receivePairingLink(url.absoluteString)
        }
    }
}
