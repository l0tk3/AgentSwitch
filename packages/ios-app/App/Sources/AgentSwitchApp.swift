import AgentSwitchKit
import AgentSwitchLive
import SwiftUI
#if DEBUG
import os
import UserNotifications
#endif

@main
struct AgentSwitchApp: App {
    @State private var model = AgentSwitchApp.makeModel()
    /// The device's push token comes to it (Live/PushTokens.swift).
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    private static var isDemo: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "uiDemo")
        #else
        return false
        #endif
    }

    init() {
        #if DEBUG
        // The sample screens touch nothing real (review #1150).
        if Self.isDemo { return }
        #endif
        HolidaySchedule.reconcile()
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
        // filesclash|filesgone|transcriptfiles|terminalpath|rooms|room|roompaused|roomended|roomcarried|roomcarriedcard|roommembers|roomcard|roomturn|roomturnfailed|roomavatar|roomavatarclassic|roomname|roomtopic|roomtopicclosed|roomtopics|roomnew|roomadd|roomrounds|roomnotes|
        // roomboard|roomsearch|roomattention|passwords|password|passwordshown|passwordedit`.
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
            case "settings", "settingstopics", "settingsrooms", "safeguardrewind", "appearance", "holidaythemes", "customlight", "customdark", "about", "licenses", "mac", "offlinemac", "macappupdate", "macappchangelog", "sessions", "transcript", "transcriptfiles",
                 "clash", "clashservice", "clashrules", "clashcheck", "clashnodes", "clashtext", "clashsource", "clashsubscription", "clashallnodes", "clashhelp", "clashhelpzh", "proxybrowser", "proxyprofile", "profiles", "profile", "keyprofile", "storage", "storageroom",
                 "passwords", "passwordimport", "password", "passwordshown", "passwordedit": model.tab = .settings
            case "edgesettings", "edgeapproval", "edgelocalapproval", "edgeactivity", "edgeactivitydetail":
                model.tab = .settings
                model.edge.loadDemo(screen: screen ?? "edgesettings", servers: model.macs.servers, active: model.profile)
            case "edgepill", "edgepilldone", "edgepillmulti", "edgepillblocked", "edgepilltunnel", "edgepillexpanded", "edgepillexpandedblocked":
                model.tab = .rooms
                model.edge.loadDemo(screen: screen ?? "edgepill", servers: model.macs.servers, active: model.profile)
            case "simpleedgepill":
                model.tab = .terminals
                model.openTerminalRequest = "a1b2c3d4"
                model.edge.loadDemo(screen: "edgepillexpanded", servers: model.macs.servers, active: model.profile)
            case "terminals", "terminalsconnecting", "terminalmenu", "terminalmenuprofile", "terminaldelete", "terminalselect", "terminaldeletemany", "terminalsearch", "terminalprofiles", "sessionelsewhere", "sessiontakeover": model.tab = .terminals
            // A long tree read again as the Mac's is (TerminalsListProbe).
            case "terminalsmany": model.tab = .terminals; TerminalsListProbe.start(model)
            case "terminal", "terminalsealed", "terminalslash", "terminalclose", "terminalkeyboard", "terminalquestion", "terminallink", "terminalpath",
                 "simple", "simplebusy", "simpleretry", "simplecompact", "simpledaybreak", "simpledaybreakclash", "simpleidle", "simpleeffort", "simplepaste", "simplestep", "simplesuggest", "simplequestion", "simpleprompt", "simplechanges", "simpleerror", "simpleerrorrate", "simpleerrorauth", "simpleerrorpixel", "simplesubagents", "simplesubagentssheet", "simplerecordui":
                model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
            case "newterminal", "newterminalbypass", "newterminalprofile", "newterminalfolder": model.tab = .terminals; model.openTerminalRequest = "new"
            // The Files tab (docs/files-v0.md §5) on the made-up disk (DemoFiles): its pages in FilesTab.demo.
            case "files", "filesopen", "filespreview", "filespreviewlong", "filesimage", "filesselect", "fileschoose", "filessensitive",
                 "filesnew", "filesnameerror", "filestrash", "filestrashbusy", "filesselectbar", "filesshare", "filesupload", "filesclash", "filesmarkdown":
                model.tab = .terminals; model.filesShown = true; model.files.openRequest = .init(path: DemoFiles.project, ticket: model.rooms.turn.ticket)
            case "fileshome", "filesscoped": model.tab = .terminals; model.filesShown = true; model.files.openRequest = .init(path: DemoFiles.home, ticket: model.rooms.turn.ticket)
            // `Show in Files` for a session whose folder is gone: its nearest level still there (files-v0 §12.4).
            case "filesgone": model.tab = .terminals; model.filesShown = true; model.files.openRequest = .init(path: "\(DemoFiles.project)/packages/gone", ticket: model.rooms.turn.ticket)
            // `+` › Files on Mac over the terminal; the Mac's files in its reply box.
            case "filessheet": model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
            case "filesreply":
                // As the Files tab hands them over, to a reply begun before (kept as a draft is).
                model.tab = .terminals; model.openTerminalRequest = "a1b2c3d4"
                ReplyDrafts.shared.reply("a1b2c3d4").text = "对照一下 "
                model.files.handoff = .init(terminal: "a1b2c3d4", picks: [MacPick(path: "\(DemoFiles.project)/src/app.ts", isFolder: false),
                                                                          MacPick(path: "\(DemoFiles.project)/.env", isFolder: false, sensitive: true)])
            // Chat Room (docs/chatroom-v0.md): the list, a room, its members, a member's card, a new room.
            case "rooms", "roomspreview", "roomnew", "roomattention", "topics", "topicsclosed": model.tab = .rooms
            case "room", "roomcode", "roompaused", "roomended", "roomcarried", "roomcarriedcard", "roomrounds", "roomnotes", "roomboard", "roomfiles", "roommembers", "roommembersremote", "roomcard", "roomcardremote", "roomturn", "roomturnfailed", "roomavatar", "roomavatarclassic", "roomname", "roomtopic", "roomtopicmention", "roomtopicclosed", "roomtopicnostatus", "roompicture", "roompicturepage", "roompicturezoom", "roompictureopen", "roompictureback", "roomswipe", "roomsend", "roomsendslow", "roomsendtwo", "roomsending", "roomchain", "roomchainlist", "roomchainopen", "roomrefs", "roomrefstopic", "roomrefsroom", "roomrefslist", "roomtopiclist", "roomtopicliststatus", "roomtopiclistopen", "roomtopics", "roomadd", "roomaddpeers", "roomsearch", "roomattach", "roomtextfiles": model.tab = .rooms; model.openRoomRequest = DemoRooms.roomId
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
                    delegate.push = model.push
                    model.startPush()
                    model.notifier.opened = { model.openTerminal($0) }
                    model.notifier.onMac = { mac, open in model.openPushed(from: mac, open) }
                    model.notifier.openedRoom = { room, topic, seq, card in
                        model.openRoom(room, at: topic == nil && seq == nil && card == nil ? nil : RoomRoute.Open(seq: seq, card: card, topic: topic))
                    }
                    model.notifier.openedEdgeJob = { jobId, nodeFp in
                        model.openEdgeJob(jobId, from: nodeFp)
                    }
                }
                .task {
                    guard !Self.isDemo else { return }
                    HolidaySchedule.reconcile()
                    while !Task.isCancelled {
                        let boundary = HolidaySchedule.nextBoundary(after: Date())
                        let delay = min(max(1, boundary.timeIntervalSinceNow + 0.5), 3600)
                        try? await Task.sleep(for: .seconds(delay))
                        guard !Task.isCancelled else { break }
                        HolidaySchedule.reconcile()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    if !Self.isDemo { HolidaySchedule.reconcile() }
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                    if !Self.isDemo { HolidaySchedule.reconcile() }
                }
                #if DEBUG
                // Simulator has no camera: `simctl launch <dev> com.agentswitch.ios -pairLink 'agentswitch://pair?p=…'`.
                .task { if let link = UserDefaults.standard.string(forKey: "pairLink") { model.receivePairingLink(link) } }
                // Any link without the system's "Open in" prompt: `-openLink agentswitch://terminal/<id>`; `-openLinkAfter 4`
                // opens it that many seconds on, over what a demo screen opened (a Live Activity tapped there, user #966).
                .task {
                    guard let link = UserDefaults.standard.string(forKey: "openLink"), let url = URL(string: link) else { return }
                    let after = UserDefaults.standard.double(forKey: "openLinkAfter")
                    if after > 0 { try? await Task.sleep(for: .seconds(after)) }
                    open(url)
                }
                // What came of a push tried in the simulator (`-pushCheckDelivered YES`): how many notifications are
                // there, and how many the extension opened — counts only, nothing they say.
                .task {
                    guard UserDefaults.standard.bool(forKey: "pushCheckDelivered") else { return }
                    let center = UNUserNotificationCenter.current()
                    let status = await center.notificationSettings().authorizationStatus.rawValue
                    let delivered = await center.deliveredNotifications()
                    let opened = delivered.filter { $0.request.content.title != "AgentSwitch" && $0.request.content.userInfo["e2e"] == nil }.count
                    Logger(subsystem: "com.agentswitch.ios", category: "push")
                        .notice("authorization \(status, privacy: .public); \(delivered.count, privacy: .public) delivered, \(opened, privacy: .public) opened")
                }
                // A sample Live Activity for looking at the island and the lock screen: `-liveDemo YES`.
                .task {
                    guard UserDefaults.standard.bool(forKey: "liveDemo") else { return }
                    let chat = UserDefaults.standard.string(forKey: "liveDemoChat")
                    let pictured = chat == "pictures" ? LiveIslandDemo.seated(classic: InterfaceLook.current.isClassic) : nil
                    let running = UserDefaults.standard.bool(forKey: "liveDemoRunning")
                    let demo = chat == "quiet" ? LiveDemo.quiet : chat != nil ? LiveDemo.chat(message: chat == "message") : running ? LiveDemo.running : LiveDemo.state
                    await model.live.sync(pictured ?? demo, macName: "Mac mini")
                }
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                lock.lockIfEnabled(); model.inFront = false; model.wentBehind = true; model.sceneBehind = true
                model.holdForCard(); model.tellFront(); model.wentBackground()
            case .active:
                if !Self.isDemo { HolidaySchedule.reconcile() }
                model.inFront = true; model.sceneBehind = false; model.resume(); model.tellFront()
                // lead #2363: what the card's extension left in the app group, into the app's own log.
                Task.detached(priority: .utility) { LiveTrail.relay() }
            default: model.inFront = false
            }
        }
    }

    /// A Live Activity's agentswitch://terminal/<id> opens that terminal; an agentswitch://pair link opens pairing, the
    /// same as a scanned QR code.
    private func open(_ url: URL) {
        if let route = EdgeTunnelLink.route(from: url) {
            switch route {
            case .stop:
                Task { await model.edge.stopAllTunnels() }
            case .focus:
                break
            }
        } else if let id = LiveLink.terminalId(from: url) {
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
