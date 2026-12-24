import AgentSwitchMacCore
import SwiftUI

/// Bilingual (`EN | 中文`, defaulting to English) `? How It Works` popover for Clash Integration (v1.5.36, v3 copy).
struct ClashHowItWorksPopover: View {
    enum Language: String, CaseIterable {
        case en = "EN"
        case zh = "中文"
    }

    @State private var language: Language
    @Environment(\.interfaceLook) private var look

    init(initialLanguage: Language = .en) {
        _language = State(initialValue: initialLanguage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(language == .en ? "How It Works & Good to Know" : "原理与使用注意事项")
                    .font(.system(size: look.isClassic ? 13.5 : 12.5, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Look.ink)
                Spacer(minLength: 8)
                languagePicker
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Look.raised)
            HairRule(color: Look.line)

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    section(
                        title: language == .en ? "How It Works" : "工作原理",
                        items: language == .en ? Self.howItWorksEN : Self.howItWorksZH
                    )
                    HairRule(color: Look.line)
                    section(
                        title: language == .en ? "Good to Know" : "使用注意事项",
                        items: language == .en ? Self.goodToKnowEN : Self.goodToKnowZH
                    )
                }
                .padding(14)
            }
            .frame(maxHeight: 560)
        }
        .frame(width: 460)
        .background(Look.ground)
    }

    @ViewBuilder
    private var languagePicker: some View {
        if look.isClassic {
            Picker("", selection: $language) {
                ForEach(Language.allCases, id: \.self) { lang in
                    Text(lang.rawValue).tag(lang)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
        } else {
            HStack(spacing: 0) {
                ForEach(Language.allCases, id: \.self) { lang in
                    let active = language == lang
                    Button { language = lang } label: {
                        Text(lang.rawValue)
                            .font(.system(size: 11, weight: active ? .bold : .regular, design: .monospaced))
                            .foregroundStyle(active ? Look.ground : Look.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(active ? Look.ink : Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
        }
    }

    private func section(title: String, items: [(title: String, body: String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if look.isClassic {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Look.ink2)
                } else {
                    Text(title.uppercased()).font(.system(size: 11, weight: .bold, design: .monospaced)).tracking(1.2).foregroundStyle(Look.ink2)
                }
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 8) {
                    Group {
                        if look.isClassic { Circle().fill(Color.signal) } else { Rectangle().fill(Color.signal) }
                    }
                    .frame(width: 5, height: 5)
                    .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Look.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(item.body)
                            .font(.system(size: 12))
                            .foregroundStyle(Look.ink2)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - v3 Bilingual Copy

    static let howItWorksEN: [(title: String, body: String)] = [
        (
            "Your Clash client runs the engine",
            "Your Clash / Mihomo client (such as Clash Verge, Mihomo Party, FlClash, etc.) hosts the mihomo core and macOS TUN privileges. AgentSwitch never runs a second proxy core."
        ),
        (
            "AgentSwitch controls your routing",
            "Your subscriptions stay in AgentSwitch, which compiles isolated AI routing groups (Claude, OpenAI, Grok, Antigravity), serves a local-only (127.0.0.1) profile URL to your Clash client, and talks directly to the running mihomo core via its local controller API."
        ),
    ]

    static let goodToKnowEN: [(title: String, body: String)] = [
        (
            "Manage daily routing here",
            "Switching nodes, testing delays, reloading rules (Apply at Once), and toggling TUN Mode take effect in the running mihomo core immediately — just leave your Clash client running quietly in the background."
        ),
        (
            "Your Clash client's window may look out of sync",
            "Live core changes don't update your Clash client's own cached UI or saved preferences. Refresh the AgentSwitch profile in your Clash client to sync its view; restarting the client restores its own saved TUN default."
        ),
        (
            "TUN toggle requires system privileges",
            "Switching TUN Mode from AgentSwitch requires your Clash client's privileged helper / Service Mode (or TUN permissions) to be enabled so macOS allows managing the virtual network interface."
        ),
        (
            "Strict region isolation for AI services",
            "AI service groups reject unsupported UDP instead of falling back to Manual (browsers automatically fall back to TCP), preventing accidental IP or region leaks."
        ),
    ]

    static let howItWorksZH: [(title: String, body: String)] = [
        (
            "你的 Clash 客户端负责运行内核",
            "Clash / Mihomo 客户端（如 Clash Verge、Mihomo Party、FlClash 等）负责托管 mihomo 内核与 macOS TUN 系统权限。AgentSwitch 不会另起第二个代理内核。"
        ),
        (
            "AgentSwitch 负责接管分流与调度",
            "你的机场订阅保存在 AgentSwitch 中；它负责编译按服务隔离的 AI 代理组（Claude、OpenAI、Grok、Antigravity），通过仅限本机访问（127.0.0.1）的订阅地址提供给 Clash 客户端，并直接通过本机控制接口与运行中的 mihomo 内核通信。"
        ),
    ]

    static let goodToKnowZH: [(title: String, body: String)] = [
        (
            "日常操作都在这里完成",
            "切换节点、测延迟、立即重载规则（Apply at Once）以及开关 TUN 模式都会实时生效于运行中的 mihomo 内核——平时让 Clash 客户端安静在后台运行即可。"
        ),
        (
            "Clash 客户端自身界面可能显得“不同步”",
            "对运行中内核的实时改动不会写回 Clash 客户端自己的缓存界面或偏好文件。如需让客户端界面同步最新分组，在 Clash 客户端里刷新一下 AgentSwitch 订阅即可；重启 Clash 客户端会恢复它自己保存的默认 TUN 状态。"
        ),
        (
            "开关 TUN 模式需要系统权限",
            "在 AgentSwitch 中直接开关 TUN 模式，需要先在 Clash 客户端里启用系统权限 / Service Mode，允许 macOS 管理虚拟网卡。"
        ),
        (
            "AI 服务启用严格区域隔离",
            "AI 代理组遇到节点不支持的 UDP 流量会直接拒绝，而不是回退到 Manual（浏览器等客户端会自动回退 TCP），避免意外走错出口 IP 或触发区域风控。"
        ),
    ]
}
