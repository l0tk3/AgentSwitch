import Foundation

/// Pixel Design System v2 flat 1-pt pixel icons for the Mac Pixel look.
///
/// Every bitmap uses an odd-centered grid (13×13 Tier A main rail/toolbar/header,
/// 11×11 Tier B inline/sidebar/menu/settings/agent marks, 7×7 & 9×9 micro indicators)
/// and at most two ink tones:
/// - `#`: primary ink (100% of current tint)
/// - `:`: secondary ink (42% of current tint)
/// - `.`: transparent
///
/// Zero drop shadows, zero 3D bevels, integer 1 pt cells so every edge lands on whole pixels.
public enum PixelIcon: String, CaseIterable, Sendable {
    // MARK: - Tier A (13×13 rail, toolbar, room header)
    case terminals
    case dispatch
    case rooms
    case browser
    case clash
    case passwords
    case settings
    case list
    case files
    case side
    case splitRight
    case splitDown
    case code
    case new
    case people
    case topics
    case search
    case more
    case record

    // MARK: - Tier B (11×11 inline, status bar, sidebar, menus, files, browser, rooms)
    case collapse
    case expand
    case plus
    case close
    case attach
    case reply
    case topicInline
    case searchInline
    case lock
    case pin
    case send
    case stop
    case bell
    case bellFilled
    case back
    case forward
    case refresh
    case home
    case preview
    case globe
    case terminalInline
    case check
    case warning
    case folder
    case doc
    case up
    case desk
    case menuPair
    case menuRestart
    case menuQuit
    case arrowRight
    case arrowTurnDownRight
    case plusCircle
    case clock
    case sparkle
    case minus

    // MARK: - Micro (7×7 / 9×9 aligned to 14 pt gutter)
    case chevronUp
    case chevronDown
    case chevronRight
    case chevronLeft
    case hash
    case at

    // MARK: - Settings sidebar (11×11)
    case settingsPairing
    case settingsNodes
    case settingsRedaction
    case settingsAgents
    case settingsEnv
    case settingsGeneral
    case settingsChannels
    case settingsStorage
    case settingsDesk
    case settingsAppearance
    case settingsTerminals
    case settingsNetwork

    // MARK: - 6 Agent CLI original pixel marks (11×11 monochrome)
    case agentClaude
    case agentCodex
    case agentOpencode
    case agentPi
    case agentGrok
    case agentAgy

    /// A cell in the icon grid.
    public struct Cell: Sendable, Equatable {
        public let x: Int
        public let y: Int
        /// `true` for primary `#` (100%), `false` for secondary `:` (42%).
        public let primary: Bool
    }

    public var width: Int { rows.first?.count ?? 0 }
    public var height: Int { rows.count }

    /// All lit cells (`#` and `:`), row by row.
    public var cells: [Cell] {
        rows.enumerated().flatMap { y, row in
            row.enumerated().compactMap { x, ch in
                switch ch {
                case "#": return Cell(x: x, y: y, primary: true)
                case ":": return Cell(x: x, y: y, primary: false)
                default: return nil
                }
            }
        }
    }

    /// Maps a CLI harness identifier to its 11×11 original pixel mark.
    public static func agent(for harness: String) -> PixelIcon {
        switch harness {
        case "claude-code": return .agentClaude
        case "codex": return .agentCodex
        case "opencode": return .agentOpencode
        case "pi": return .agentPi
        case "grok": return .agentGrok
        case "agy", "antigravity": return .agentAgy
        default: return .agentPi
        }
    }

    /// Maps an existing `PixelArt` 1-bit sprite (or optional `ShadedSprite` override) to its Pixel v2 icon.
    public static func standing(for rows: [String], shaded: ShadedSprite? = nil) -> PixelIcon? {
        if let shaded {
            switch shaded {
            case .lockSmall: return .lock
            case .lock: return .lock
            case .search: return .search
            case .more: return .more
            case .side: return .side
            case .files: return .files
            case .people: return .people
            case .passwords: return .passwords
            case .dispatch: return .dispatch
            case .terminals: return .terminals
            case .browser: return .browser
            case .clash: return .clash
            case .rooms: return .rooms
            case .settings: return .settings
            case .list: return .list
            case .splitRight: return .splitRight
            case .splitDown: return .splitDown
            case .new: return .new
            default: break
            }
        }
        switch rows {
        case PixelArt.railTerminals: return .terminals
        case PixelArt.railDispatch, PixelArt.markRows: return .dispatch
        case PixelArt.railRooms: return .rooms
        case PixelArt.railBrowser: return .browser
        case PixelArt.railClash: return .clash
        case PixelArt.railPasswords: return .passwords
        case PixelArt.toolbarSettings: return .settings
        case PixelArt.toolbarList: return .list
        case PixelArt.toolbarFiles: return .files
        case PixelArt.toolbarSide: return .side
        case PixelArt.toolbarSplitRight: return .splitRight
        case PixelArt.toolbarSplitDown: return .splitDown
        case PixelArt.toolbarCode: return .code
        case PixelArt.toolbarNew: return .new
        case PixelArt.toolbarPeople: return .people
        case PixelArt.toolbarRecord: return .record
        case PixelArt.lock: return .lock
        case PixelArt.menuPair: return .menuPair
        case PixelArt.menuRestart: return .menuRestart
        case PixelArt.menuQuit: return .menuQuit
        case PixelArt.terminalWindow: return .terminalInline
        default:
            if let harness = PixelArt.agents.first(where: { $0.value == rows })?.key {
                return agent(for: harness)
            }
            return nil
        }
    }

    /// Maps a `LookGlyph(glyph:symbol:)` pair to its crisp Pixel v2 icon.
    public static func forGlyph(_ glyph: String, symbol: String) -> PixelIcon? {
        switch glyph {
        case "‹": return .back
        case "›": return .forward
        default: break
        }
        switch symbol {
        case "magnifyingglass": return .searchInline
        case "plus": return .plus
        case "plus.circle": return .plusCircle
        case "xmark": return .close
        case "paperclip": return .attach
        case "arrowshape.turn.up.left": return .reply
        case "bubble.left.and.text.bubble.right": return .topicInline
        case "chevron.down": return .chevronDown
        case "chevron.right": return .chevronRight
        case "chevron.left": return .chevronLeft
        case "chevron.up": return .up
        case "chevron.left.2": return .collapse
        case "chevron.right.2": return .expand
        case "house": return .home
        case "folder": return .folder
        case "doc": return .doc
        case "lock": return .lock
        case "pin.fill", "pin": return .pin
        case "checkmark", "checkmark.circle.fill": return .check
        case "exclamationmark.triangle", "exclamationmark.triangle.fill": return .warning
        case "person.crop.circle.badge.checkmark": return .desk
        case "ellipsis": return .more
        case "arrow.clockwise": return .refresh
        case "arrow.up", "arrow.up.circle.fill": return .send
        case "stop.fill": return .stop
        case "bell": return .bell
        case "bell.fill": return .bellFilled
        case "globe": return .globe
        case "terminal": return .terminalInline
        case "arrow.right": return .arrowRight
        case "arrow.turn.down.right": return .arrowTurnDownRight
        case "clock": return .clock
        case "minus": return .minus
        default:
            break
        }
        switch glyph {
        case "«": return .collapse
        case "»": return .expand
        case "+": return .plus
        case "×": return .close
        case "⎘": return .attach
        case "↩": return .reply
        case "≡": return .topicInline
        case "⌕": return .searchInline
        case "▾": return .chevronDown
        case "▸": return .chevronRight
        case "▴": return .chevronUp
        case "‹": return .back
        case "›": return .forward
        case "↻": return .refresh
        case "⌂", "~": return .home
        case "▄": return .preview
        case "⊤": return .pin
        case "✓": return .check
        case "!": return .warning
        case "↑": return .up
        case "◆": return .desk
        case "⋯": return .more
        case "#": return .hash
        case "@": return .at
        case "▣": return .lock
        default: return nil
        }
    }

    // MARK: - Bitmap Rows

    public var rows: [String] {
        switch self {
        // --- Tier A (13×13, more 12×12) ---
        case .terminals:
            return [
                ".............",
                "#############",
                "#:::::::::::#",
                "#############",
                "#...........#",
                "#.#.........#",
                "#..#........#",
                "#...#.......#",
                "#..#........#",
                "#.#...###...#",
                "#...........#",
                "#############",
                ".............",
            ]
        case .dispatch:
            return [
                ".............",
                "..........###",
                ".....########",
                "....#.....###",
                "...#.........",
                "###.......:::",
                "###::::::::::",
                "###.......:::",
                "...:.........",
                "....:.....:::",
                ".....::::::::",
                "..........:::",
                ".............",
            ]
        case .rooms:
            return [
                ".............",
                "#############",
                "#...........#",
                "#..#######..#",
                "#...........#",
                "#..:::::....#",
                "#...........#",
                "#...........#",
                "####..#######",
                "...#.#.......",
                "...##........",
                "...#.........",
                ".............",
            ]
        case .browser:
            return [
                "....#####....",
                "..##.:.:.##..",
                ".#..:...:..#.",
                ".#..:...:..#.",
                "#...:...:...#",
                "#...:...:...#",
                "#:::::::::::#",
                "#...:...:...#",
                "#...:...:...#",
                ".#..:...:..#.",
                ".#..:...:..#.",
                "..##.:.:.##..",
                "....#####....",
            ]
        case .clash:
            return [
                ".............",
                ".#.........#.",
                ".##.......##.",
                ".#.#.....#.#.",
                ".#..#####..#.",
                "#...........#",
                "#..##...##..#",
                "#...#...#...#",
                "#.....:.....#",
                ".#.........#.",
                "..##.....##..",
                "....#####....",
                ".............",
            ]
        case .passwords:
            return [
                ".............",
                "....#####....",
                "...#.....#...",
                "...#.....#...",
                "...#.....#...",
                ".###########.",
                ".#.........#.",
                ".#...###...#.",
                ".#....#....#.",
                ".#....#....#.",
                ".#.........#.",
                ".###########.",
                ".............",
            ]
        case .settings:
            return [
                ".............",
                "...##........",
                "#####::::::::",
                "...##........",
                ".............",
                "........##...",
                "##########:::",
                "........##...",
                ".............",
                ".....##......",
                "#######::::::",
                ".....##......",
                ".............",
            ]
        case .list:
            return [
                ".............",
                "#############",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#:::#.......#",
                "#############",
                ".............",
            ]
        case .files:
            return [
                ".............",
                "#####........",
                "#:::#........",
                "#:::#########",
                "#...........#",
                "#...........#",
                "#...........#",
                "#...........#",
                "#...........#",
                "#...........#",
                "#...........#",
                "#############",
                ".............",
            ]
        case .side:
            return [
                ".............",
                "#############",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#.......#:::#",
                "#############",
                ".............",
            ]
        case .splitRight:
            return [
                ".............",
                "#############",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#.....#:::::#",
                "#############",
                ".............",
            ]
        case .splitDown:
            return [
                ".............",
                "#############",
                "#...........#",
                "#...........#",
                "#...........#",
                "#...........#",
                "#############",
                "#:::::::::::#",
                "#:::::::::::#",
                "#:::::::::::#",
                "#:::::::::::#",
                "#############",
                ".............",
            ]
        case .code:
            return [
                ".............",
                ".......#.....",
                ".......#.....",
                "...#..#..#...",
                "..#...#...#..",
                ".#...#.....#.",
                "#....#......#",
                ".#..#......#.",
                "..#.#.....#..",
                "...#.....#...",
                "....#........",
                "....#........",
                ".............",
            ]
        case .new:
            return [
                ".............",
                "......#......",
                "......#......",
                "......#......",
                "......#......",
                "......#......",
                ".###########.",
                "......#......",
                "......#......",
                "......#......",
                "......#......",
                "......#......",
                ".............",
            ]
        case .people:
            return [
                ".............",
                "...###.......",
                "..#...#......",
                "..#...#..:::.",
                "...###...:.:.",
                ".........:::.",
                "..#####......",
                ".#.....#.:::.",
                ".#.....#....:",
                ".#.....#....:",
                ".#######.::::",
                ".............",
                ".............",
            ]
        case .topics:
            return [
                ".............",
                "....:::::::::",
                "....:.......:",
                "#########...:",
                "#.......#...:",
                "#.:::::.#...:",
                "#.......#...:",
                "#.......#::::",
                "###..####....",
                "..#.#........",
                "..##.........",
                ".............",
                ".............",
            ]
        case .search:
            return [
                ".............",
                "...####......",
                "..#....#.....",
                ".#......#....",
                ".#......#....",
                ".#......#....",
                ".#......#....",
                "..#....#.....",
                "...####.#....",
                ".........#...",
                "..........#..",
                "...........#.",
                ".............",
            ]
        case .more:
            return [
                "............",
                "............",
                "............",
                "............",
                "............",
                ".##..##..##.",
                ".##..##..##.",
                "............",
                "............",
                "............",
                "............",
                "............",
            ]
        case .record:
            return [
                ".............",
                ".###########.",
                ".#.........#.",
                ".#.#######.#.",
                ".#.........#.",
                ".#.:::::::.#.",
                ".#.........#.",
                ".#.#####...#.",
                ".#.........#.",
                ".#.:::::...#.",
                ".#.........#.",
                ".###########.",
                ".............",
            ]

        // --- Tier B (11×11) ---
        case .collapse:
            return [
                "...........",
                "...........",
                "....#...#..",
                "...#...#...",
                "..#...#....",
                ".#...#.....",
                "..#...#....",
                "...#...#...",
                "....#...#..",
                "...........",
                "...........",
            ]
        case .expand:
            return [
                "...........",
                "...........",
                "..#...#....",
                "...#...#...",
                "....#...#..",
                ".....#...#.",
                "....#...#..",
                "...#...#...",
                "..#...#....",
                "...........",
                "...........",
            ]
        case .plus:
            return [
                "...........",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".#########.",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                "...........",
            ]
        case .close:
            return [
                "...........",
                "...........",
                "..#.....#..",
                "...#...#...",
                "....#.#....",
                ".....#.....",
                "....#.#....",
                "...#...#...",
                "..#.....#..",
                "...........",
                "...........",
            ]
        case .attach:
            return [
                "...........",
                ".....###...",
                "....#...#..",
                "...#.....#.",
                "..#..#..#..",
                ".#..#..#...",
                ".#.#..#....",
                ".#.#.#.....",
                ".#..#......",
                "..##.......",
                "...........",
            ]
        case .reply:
            return [
                "...........",
                "...........",
                "....#......",
                "...#.......",
                "..######...",
                "...#....#..",
                "....#....#.",
                ".........#.",
                ".......##..",
                "...........",
                "...........",
            ]
        case .topicInline:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.#####.#.",
                ".#.......#.",
                ".#.:::...#.",
                ".#.......#.",
                ".###..####.",
                "...#.#.....",
                "...##......",
                "...........",
            ]
        case .searchInline:
            return [
                "...........",
                "..####.....",
                ".#....#....",
                "#......#...",
                "#......#...",
                "#......#...",
                ".#....#....",
                "..####.#...",
                "........#..",
                ".........#.",
                "...........",
            ]
        case .lock:
            return [
                "...........",
                "...#####...",
                "..#.....#..",
                "..#.....#..",
                ".#########.",
                ".#.......#.",
                ".#...#...#.",
                ".#...#...#.",
                ".#.......#.",
                ".#########.",
                "...........",
            ]
        case .pin:
            return [
                "...........",
                "......##...",
                ".....#..#..",
                "....#....#.",
                "...#....#..",
                "....#..#...",
                "...###.....",
                "..#..#.....",
                ".#.........",
                "...........",
                "...........",
            ]
        case .send:
            return [
                "...........",
                ".....#.....",
                "....###....",
                "...#.#.#...",
                "..#..#..#..",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                "...........",
            ]
        case .stop:
            return [
                "...........",
                "...........",
                "..#######..",
                "..#######..",
                "..#######..",
                "..#######..",
                "..#######..",
                "..#######..",
                "..#######..",
                "...........",
                "...........",
            ]
        case .bell:
            return [
                "...........",
                ".....#.....",
                "...#####...",
                "..#.....#..",
                "..#.....#..",
                "..#.....#..",
                ".#.......#.",
                ".#########.",
                "...........",
                "....###....",
                "...........",
            ]
        case .bellFilled:
            return [
                "...........",
                ".....#.....",
                "...#####...",
                "..#######..",
                "..#######..",
                "..#######..",
                ".#########.",
                ".#########.",
                "...........",
                "....###....",
                "...........",
            ]
        case .back:
            return [
                "...........",
                "...........",
                "......#....",
                ".....#.....",
                "....#......",
                "...#.......",
                "....#......",
                ".....#.....",
                "......#....",
                "...........",
                "...........",
            ]
        case .forward:
            return [
                "...........",
                "...........",
                "....#......",
                ".....#.....",
                "......#....",
                ".......#...",
                "......#....",
                ".....#.....",
                "....#......",
                "...........",
                "...........",
            ]
        case .refresh:
            return PixelIcon.menuRestart.rows
        case .home:
            return [
                "...........",
                ".....#.....",
                "....#.#....",
                "...#...#...",
                "..#.....#..",
                ".#.......#.",
                "..#.....#..",
                "..#..#..#..",
                "..#..#..#..",
                "..#######..",
                "...........",
            ]
        case .preview:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.......#.",
                ".#.......#.",
                ".#########.",
                ".#:::::::#.",
                ".#:::::::#.",
                ".#:::::::#.",
                ".#########.",
                "...........",
            ]
        case .globe:
            return [
                "...........",
                "...#####...",
                "..#.:.:.#..",
                ".#..:.:..#.",
                ".#..:.:..#.",
                ".#:::::::#.",
                ".#..:.:..#.",
                ".#..:.:..#.",
                "..#.:.:.#..",
                "...#####...",
                "...........",
            ]
        case .terminalInline:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.#.....#.",
                ".#..#....#.",
                ".#...#...#.",
                ".#..#....#.",
                ".#.#..##.#.",
                ".#.......#.",
                ".#########.",
                "...........",
            ]
        case .check:
            return [
                "...........",
                "...........",
                ".........#.",
                "........#..",
                ".......#...",
                ".#....#....",
                "..#..#.....",
                "...##......",
                "...........",
                "...........",
                "...........",
            ]
        case .warning:
            return [
                "...........",
                ".....#.....",
                "....#.#....",
                "....#.#....",
                "...#.#.#...",
                "...#.#.#...",
                "..#..#..#..",
                "..#.....#..",
                ".#...#...#.",
                ".#########.",
                "...........",
            ]
        case .folder:
            return [
                "...........",
                ".####......",
                ".#::######.",
                ".#.......#.",
                ".#.......#.",
                ".#.......#.",
                ".#.......#.",
                ".#.......#.",
                ".#########.",
                "...........",
                "...........",
            ]
        case .doc:
            return [
                "...........",
                "..#####....",
                "..#...##...",
                "..#....##..",
                "..#.:::.#..",
                "..#.....#..",
                "..#.:::.#..",
                "..#.....#..",
                "..#######..",
                "...........",
                "...........",
            ]
        case .up:
            return [
                "...........",
                "...........",
                ".....#.....",
                "....#.#....",
                "...#.#.#...",
                "..#..#..#..",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                "...........",
                "...........",
            ]
        case .desk:
            return [
                "...........",
                ".....#.....",
                "....#.#....",
                "...#...#...",
                "..#..#..#..",
                ".#..###..#.",
                "..#..#..#..",
                "...#...#...",
                "....#.#....",
                ".....#.....",
                "...........",
            ]
        case .menuPair:
            return [
                "...........",
                ".###.#.###.",
                ".#.#...#.#.",
                ".###.#.###.",
                ".....#.....",
                ".#.##.#.##.",
                ".....#.....",
                ".###..#.#..",
                ".#.#.#..##.",
                ".###.#.#.#.",
                "...........",
            ]
        case .menuRestart:
            return [
                "...........",
                "...####.#..",
                "..#....##..",
                ".#....###..",
                ".#.........",
                ".#.......#.",
                ".........#.",
                "..###....#.",
                "..##....#..",
                "..#.####...",
                "...........",
            ]
        case .menuQuit:
            return [
                "...........",
                ".....#.....",
                "...#.#.#...",
                "..#..#..#..",
                ".#...#...#.",
                ".#...#...#.",
                ".#.......#.",
                ".#.......#.",
                "..#.....#..",
                "...#####...",
                "...........",
            ]
        case .arrowRight:
            return [
                "...........",
                "...........",
                ".....#.....",
                "......#....",
                ".......#...",
                ".#########.",
                ".......#...",
                "......#....",
                ".....#.....",
                "...........",
                "...........",
            ]
        case .arrowTurnDownRight:
            return [
                "...........",
                "..#........",
                "..#........",
                "..#........",
                "..#...#....",
                "..#....#...",
                "..#######..",
                ".......#...",
                "......#....",
                "...........",
                "...........",
            ]
        case .plusCircle:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#...#...#.",
                ".#...#...#.",
                ".#.#####.#.",
                ".#...#...#.",
                ".#...#...#.",
                ".#.......#.",
                ".#########.",
                "...........",
            ]
        case .clock:
            return [
                "...........",
                "...#####...",
                "..#.....#..",
                ".#...#...#.",
                ".#...#...#.",
                ".#...###.#.",
                ".#.......#.",
                ".#.......#.",
                "..#.....#..",
                "...#####...",
                "...........",
            ]
        case .sparkle:
            return [
                "...........",
                ".....#.....",
                ".....#.....",
                "..:..#..:..",
                "....###....",
                ".#########.",
                "....###....",
                "..:..#..:..",
                ".....#.....",
                ".....#.....",
                "...........",
            ]
        case .minus:
            return [
                "...........",
                "...........",
                "...........",
                "...........",
                "...........",
                "..#######..",
                "...........",
                "...........",
                "...........",
                "...........",
                "...........",
            ]

        // --- Micro (7×7 / 9×9) ---
        case .chevronUp:
            return [
                ".......",
                ".......",
                "...#...",
                "..###..",
                ".#####.",
                ".......",
                ".......",
            ]
        case .chevronDown:
            return [
                ".......",
                ".......",
                ".#####.",
                "..###..",
                "...#...",
                ".......",
                ".......",
            ]
        case .chevronRight:
            return [
                ".......",
                "..#....",
                "..##...",
                "..###..",
                "..##...",
                "..#....",
                ".......",
            ]
        case .chevronLeft:
            return [
                ".......",
                "....#..",
                "...##..",
                "..###..",
                "...##..",
                "....#..",
                ".......",
            ]
        case .hash:
            return [
                ".........",
                "..#...#..",
                ".#######.",
                "..#...#..",
                "..#...#..",
                "..#...#..",
                ".#######.",
                "..#...#..",
                ".........",
            ]
        case .at:
            return [
                ".........",
                "..#####..",
                ".#.....#.",
                "#..###..#",
                "#.#..#..#",
                "#.#..#..#",
                "#..####..",
                ".#.......",
                "..#####..",
            ]

        // --- Settings sidebar (11×11) ---
        case .settingsPairing:
            return PixelIcon.menuPair.rows
        case .settingsNodes:
            return [
                "...........",
                "....###....",
                "....#.#....",
                "....###....",
                "...:...:...",
                "..:.....:..",
                ".###...###.",
                ".#.#...#.#.",
                ".###:::###.",
                "...........",
                "...........",
            ]
        case .settingsRedaction:
            return [
                "...........",
                "........#..",
                "...####.#..",
                "..#....#...",
                ".#..##..#..",
                "#..#::#..#.",
                ".#..##..#..",
                "...#....#..",
                "..#.####...",
                "..#........",
                "...........",
            ]
        case .settingsAgents:
            return [
                "...........",
                "....###....",
                "..##...##..",
                ".#..:::..#.",
                ".#:.....:#.",
                ".#..:#:..#.",
                ".#...#...#.",
                ".#...#...#.",
                "..##.#.##..",
                "....###....",
                "...........",
            ]
        case .settingsEnv:
            return [
                "...........",
                ".##..#####.",
                ".##........",
                "...........",
                ".##..#####.",
                ".##........",
                "...........",
                ".::..:::::.",
                ".::........",
                "...........",
                "...........",
            ]
        case .settingsGeneral:
            return [
                "...........",
                "..##.......",
                "####:::::::",
                "..##.......",
                ".......##..",
                "#########::",
                ".......##..",
                "....##.....",
                "######:::::",
                "....##.....",
                "...........",
            ]
        case .settingsChannels:
            return PixelIcon.topicInline.rows
        case .settingsStorage:
            return [
                "...........",
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.......#.",
                ".#########.",
                ".#..:::..#.",
                ".#.......#.",
                ".#########.",
                "...........",
                "...........",
            ]
        case .settingsDesk:
            return PixelIcon.desk.rows
        case .settingsAppearance:
            return [
                "...........",
                "...#####...",
                "..##::###..",
                ".#::::####.",
                ".#::::####.",
                ".#::::####.",
                ".#::::####.",
                ".#::::####.",
                "..##::###..",
                "...#####...",
                "...........",
            ]
        case .settingsTerminals:
            return PixelIcon.terminalInline.rows
        case .settingsNetwork:
            return [
                "...........",
                "..#######..",
                ".#.......#.",
                "...#####...",
                "..#.....#..",
                "....###....",
                ".....#.....",
                "....:#:....",
                ".....#.....",
                "...#####...",
                "...........",
            ]

        // --- 6 Agent CLI original pixel marks (11×11 monochrome) ---
        case .agentClaude:
            return [
                "...........",
                "...........",
                ".#########.",
                ".##.###.##.",
                "###########",
                "###########",
                ".#########.",
                ".#.#...#.#.",
                ".#.#...#.#.",
                "...........",
                "...........",
            ]
        case .agentCodex:
            return [
                "...........",
                "...........",
                ".##........",
                "..##.......",
                "...##......",
                "....##.....",
                "...##......",
                "..##.......",
                ".##...####.",
                "...........",
                "...........",
            ]
        case .agentOpencode:
            return [
                "...........",
                "..#######..",
                "..#######..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..#######..",
                "..#######..",
                "...........",
            ]
        case .agentPi:
            return [
                "...........",
                "...........",
                "..##.......",
                "..##.......",
                "..####::::.",
                "..####::::.",
                "..##::####.",
                "..##::####.",
                "..##..::::.",
                "..##..::::.",
                "...........",
            ]
        case .agentGrok:
            return [
                "...........",
                "........##.",
                "...####.#..",
                "..#....#...",
                ".#....#..#.",
                ".#...#...#.",
                ".#..#....#.",
                "..##....#..",
                ".##.####...",
                "...........",
                "...........",
            ]
        case .agentAgy:
            return [
                "...........",
                "....###....",
                "...#####...",
                "..###.###..",
                "..::...::..",
                ".####.####.",
                ".###...###.",
                "###.....###",
                "##.......##",
                "...........",
                "...........",
            ]
        }
    }
}
