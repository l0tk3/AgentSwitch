import Foundation

/// Pixel Design System v2 flat 1–2 tone pixel icons shared across iOS App, Live Activity, Dynamic Island, and Widgets.
///
/// Mirrors all 78 bitmaps of Mac's `PixelIcons.swift` bit-for-bit plus 14 mobile-specific icons (92 total):
/// - `#`: primary ink (100% of current tint)
/// - `:`: secondary ink (42% of current tint)
/// - `.`: transparent
///
/// Zero drop shadows, zero 3D bevels, odd-centered grids, snapped to exact integer device pixels via `cell(scale:points:)`.
public enum PixelIcon: String, CaseIterable, Sendable {
    // MARK: - Tier A (13×13 tabs, main chrome, headers)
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

    // MARK: - Tier B (11×11 inline, bars, menus, files, browser, rooms)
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

    // MARK: - Micro (7×7 / 9×9)
    case chevronUp
    case chevronDown
    case chevronRight
    case chevronLeft
    case hash
    case at

    // MARK: - Settings (11×11)
    case settingsPairing
    case settingsNodes
    case settingsRedaction
    case settingsAgents
    case settingsProfiles
    case settingsAddons
    case settingsEnv
    case settingsGeneral
    case settingsChannels
    case settingsStorage
    case settingsDesk

    // MARK: - 6 Agent CLI original pixel marks (11×11 monochrome)
    case agentClaude
    case agentCodex
    case agentOpencode
    case agentPi
    case agentGrok
    case agentAgy

    // MARK: - Mobile-specific (11×11 odd-centered flat 1–2 tone)
    case share
    case trash
    case keyboard
    case keyboardHide
    case wifiSlash
    case camera
    case photo
    case qrcode
    case filter
    case pause
    case handRaised
    case rewind
    case arrowDown
    case export

    /// A cell in the icon grid.
    public struct Cell: Sendable, Equatable {
        public let x: Int
        public let y: Int
        /// `true` for primary `#` (100%), `false` for secondary `:` (42%).
        public let primary: Bool
    }

    /// Mobile size tiers snapped to exact physical device pixels so edges never blur.
    public enum Tier: Sendable, Equatable {
        /// Bottom Tab Bar (13×13 @ ~1.67 pt → 5 px on 3×, 3 px on 2×; ~21.7 pt).
        case nav
        /// NavBar / Toolbar / Composer / Menu actions (~1.67 pt → ~18–22 pt).
        case bar
        /// Inline rows, Agent marks, Widgets, Dynamic Island expanded (~1.33 pt → ~15 pt).
        case inline
        /// Micro chevrons, Dynamic Island compact, tight badges (~1.33 pt on 7×7/9×9, 1 pt on 11×11).
        case micro
        /// Lock Screen / Empty state hero icon (integer 3 pt → 33–39 pt).
        case hero

        public var targetPoints: Double {
            switch self {
            case .nav: 1.67
            case .bar: 1.67
            case .inline: 1.33
            case .micro: 1.25
            case .hero: 3.0
            }
        }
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

    /// Snaps a target cell size in points to an exact whole number of physical pixels on `scale`.
    public static func cell(scale: Double, points: Double) -> Double {
        let s = max(1, scale)
        return max(1, (points * s).rounded()) / s
    }

    /// Maps an executor harness id to its 11×11 monochrome CLI pixel mark.
    public static func agent(for harness: String) -> PixelIcon? {
        switch harness {
        case "claude-code", "claude": return .agentClaude
        case "codex": return .agentCodex
        case "opencode": return .agentOpencode
        case "pi": return .agentPi
        case "grok": return .agentGrok
        case "agy", "antigravity": return .agentAgy
        default: return nil
        }
    }

    /// Maps a legacy `ShadedSprite` to its flat Pixel v2 replacement.
    public static func forShaded(_ shaded: ShadedSprite) -> PixelIcon? {
        switch shaded {
        case ShadedSprite.terminals: return .terminals
        case ShadedSprite.dispatch: return .dispatch
        case ShadedSprite.browser: return .browser
        case ShadedSprite.settings: return .settings
        case ShadedSprite.list: return .list
        case ShadedSprite.splitRight: return .splitRight
        case ShadedSprite.splitDown: return .splitDown
        case ShadedSprite.new: return .new
        case ShadedSprite.lock, ShadedSprite.lockSmall: return .lock
        case ShadedSprite.stack: return .terminals
        default:
            if let harness = ShadedSprite.agents.first(where: { $0.value == shaded })?.key {
                return agent(for: harness)
            }
            return nil
        }
    }

    /// Maps a `LookGlyph(glyph:symbol:)` pair to its crisp Pixel v2 icon.
    public static func forGlyph(_ glyph: String, symbol: String) -> PixelIcon? {
        switch symbol {
        case "magnifyingglass": return .searchInline
        case "plus": return .plus
        case "plus.circle": return .plusCircle
        case "xmark", "xmark.circle.fill": return .close
        case "paperclip": return .attach
        case "arrowshape.turn.up.left": return .reply
        case "bubble.left.and.text.bubble.right", "bubble.left.and.bubble.right.fill", "bubble.left.fill": return .topics
        case "chevron.down": return .chevronDown
        case "chevron.right": return .chevronRight
        case "chevron.left": return .chevronLeft
        case "chevron.up": return .chevronUp
        case "chevron.backward": return .back
        case "chevron.forward": return .forward
        case "chevron.left.2": return .collapse
        case "chevron.right.2": return .expand
        case "house": return .home
        case "folder": return .folder
        case "doc", "doc.text": return .doc
        case "lock", "lock.fill": return .lock
        case "pin.fill", "pin": return .pin
        case "checkmark", "checkmark.circle.fill": return .check
        case "exclamationmark.triangle", "exclamationmark.triangle.fill", "exclamationmark.circle.fill", "exclamationmark": return .warning
        case "person.crop.circle.badge.checkmark", "point.3.filled.connected.trianglepath.dotted": return .desk
        case "ellipsis", "ellipsis.circle": return .more
        case "arrow.clockwise": return .refresh
        case "arrow.counterclockwise": return .rewind
        case "arrow.up", "arrow.up.circle.fill": return .send
        case "arrow.down": return .arrowDown
        case "stop.fill": return .stop
        case "bell": return .bell
        case "bell.fill": return .bellFilled
        case "globe": return .globe
        case "terminal": return .terminalInline
        case "arrow.right": return .arrowRight
        case "arrow.turn.down.right": return .arrowTurnDownRight
        case "clock": return .clock
        case "minus": return .minus
        case "square.and.arrow.up": return .share
        case "square.and.arrow.down": return .export
        case "trash": return .trash
        case "keyboard": return .keyboard
        case "keyboard.chevron.compact.down": return .keyboardHide
        case "wifi.slash": return .wifiSlash
        case "camera", "camera.fill": return .camera
        case "photo": return .photo
        case "qrcode": return .qrcode
        case "line.3.horizontal.decrease.circle", "line.3.horizontal.decrease.circle.fill": return .filter
        case "pause", "pause.fill": return .pause
        case "hand.raised", "hand.raised.fill": return .handRaised
        default: break
        }
        switch glyph {
        case "«": return .collapse
        case "»": return .expand
        case "+": return .plus
        case "×", "✕": return .close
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
        case "↺": return .rewind
        case "⌂", "~": return .home
        case "▄": return .preview
        case "⊤": return .pin
        case "✓": return .check
        case "!", "⚠": return .warning
        case "↑": return .send
        case "↓": return .arrowDown
        case "→": return .send
        case "↘": return .export
        case "■": return .stop
        case "◆": return .desk
        case "⋯": return .more
        case "#": return .hash
        case "@": return .at
        case "▣", "⌧": return .lock
        case "⧗": return .clock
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
        case .settingsProfiles:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.###...#.",
                ".#.#.#:::#.",
                ".#.###...#.",
                ".#.....::#.",
                ".#.#####.#.",
                ".#.......#.",
                ".#########.",
                "...........",
            ]
        case .settingsAddons:
            return [
                "...........",
                "....###....",
                "..##...##..",
                ".#.......#.",
                "..##...##..",
                "....###....",
                ".:.......:.",
                "..::...::..",
                "....:::....",
                "...........",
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
        // --- Mobile-specific (11×11) ---
        case .share:
            return [
                "...........",
                ".....#.....",
                "....###....",
                "...#.#.#...",
                ".....#.....",
                "..#..#..#..",
                "..#..#..#..",
                "..#.....#..",
                "..#:::::#..",
                "..#######..",
                "...........",
            ]
        case .trash:
            return [
                "...........",
                "....###....",
                ".#########.",
                "..#.....#..",
                "..#.#.#.#..",
                "..#.#.#.#..",
                "..#.#.#.#..",
                "..#.#.#.#..",
                "..#:::::#..",
                "..#######..",
                "...........",
            ]
        case .keyboard:
            return [
                "...........",
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.#.#.#.#.",
                ".#.......#.",
                ".#.:###:.#.",
                ".#.......#.",
                ".#########.",
                "...........",
                "...........",
            ]
        case .keyboardHide:
            return [
                "...........",
                ".#########.",
                ".#.#.#.#.#.",
                ".#.:###:.#.",
                ".#########.",
                "...........",
                "...........",
                "...#####...",
                "....###....",
                ".....#.....",
                "...........",
            ]
        case .wifiSlash:
            return [
                "...........",
                ".#.........",
                "..#######..",
                ".#.#.....#.",
                "....#......",
                "..##.#.##..",
                "......#....",
                "....#..#...",
                ".....#..#..",
                ".........#.",
                "...........",
            ]
        case .camera:
            return [
                "...........",
                "...#####...",
                "..#.....#..",
                ".#########.",
                ".#..###..#.",
                ".#..#:#..#.",
                ".#..###..#.",
                ".#.......#.",
                ".#########.",
                "...........",
                "...........",
            ]
        case .photo:
            return [
                "...........",
                ".#########.",
                ".#.......#.",
                ".#.#.....#.",
                ".#....#..#.",
                ".#.#.#:#.#.",
                ".#:#::#::#.",
                ".#:::::::#.",
                ".#########.",
                "...........",
                "...........",
            ]
        case .qrcode:
            return PixelIcon.menuPair.rows
        case .filter:
            return [
                "...........",
                "...........",
                ".#########.",
                "...........",
                "..#######..",
                "...........",
                "...#####...",
                "...........",
                "....###....",
                "...........",
                "...........",
            ]
        case .pause:
            return [
                "...........",
                "...........",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "..##...##..",
                "...........",
                "...........",
            ]
        case .handRaised:
            return [
                "...........",
                "....#.#....",
                "..#.#.#.#..",
                "..#.#.#.#..",
                "..#.#.#.#..",
                "..#######..",
                "..#:::::#..",
                "..#:::::#..",
                "...#####...",
                "....###....",
                "...........",
            ]
        case .rewind:
            return [
                "...........",
                "...#.......",
                "..###.###..",
                ".###....#..",
                "..#......#.",
                ".........#.",
                "..#......#.",
                "..#.....#..",
                "...#####...",
                "...........",
                "...........",
            ]
        case .arrowDown:
            return [
                "...........",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                ".....#.....",
                "..#..#..#..",
                "...#.#.#...",
                "....###....",
                ".....#.....",
                "...........",
            ]
        case .export:
            return [
                "...........",
                ".....#.....",
                ".....#.....",
                "..#..#..#..",
                "...#.#.#...",
                "....###....",
                ".#...#...#.",
                ".#.......#.",
                ".#:::::::#.",
                ".#########.",
                "...........",
            ]
        }
    }
}
