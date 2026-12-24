import AgentSwitchMacCore
import SwiftUI

/// 配对: the link from `POST /pairing` as a QR code, the code with a countdown, and the result once a phone pairs.
struct PairingView: View {
    @Environment(AppModel.self) private var model

    private var session: PairingSession { model.pairingSession }

    var body: some View {
        if !model.remoteEnabled {
            EmptyPage(title: "iPhone Off", symbol: "iphone.slash", message: "Turn on iPhone access to pair and connect") {
                Button("Turn On") { model.setRemoteAccess(true) }
            }
        } else if !model.daemonReady {
            EmptyPage(title: "Service Not Ready", symbol: "hourglass", message: model.daemonLine.text)
        } else {
            Form {
                Section {
                    PairingCodeView()
                }
                Section {
                    Toggle("Use It Too", isOn: Binding(get: { session.back }, set: { session.back = $0 }))
                }
                if let paired = session.paired {
                    Section {
                        Label("Paired \(paired.name) (\(platformName(paired.platform)))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                if let problem = session.problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention).textSelection(.enabled)
                    }
                }
                if let payload = session.pairing?.payload {
                    Section {
                        LabeledContent("Name", value: payload.name)
                        LabeledContent("Port", value: String(payload.port))
                        LabeledContent("LAN", value: payload.lan.isEmpty ? "None" : payload.lan.joined(separator: ", "))
                        LabeledContent("Tailscale", value: payload.tailnet.isEmpty ? "None · Same LAN Only" : payload.tailnet.joined(separator: ", "))
                        LabeledContent("Cert Fingerprint", value: String(payload.fp.prefix(16)) + "…")
                        // Only from a service that still puts the old gate's public key in the code.
                        if let gate = payload.gate { LabeledContent("Gateway Key", value: "\(gate.keypair) · \(gate.publicKey.prefix(12))…") }
                    } header: {
                        SectionLabel("QR Contents")
                    }
                    .textSelection(.enabled)
                }
            }
            .settingsForm()
        }
    }
}

/// The pairing code: QR on the left; code, countdown and the two buttons on the right. Also the wizard's 配对手机 step.
struct PairingCodeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.onScreen) private var onScreen
    @Environment(\.interfaceLook) private var look
    /// Return presses 生成配对码; off inside the wizard, where Return is 继续.
    var returnGenerates = true

    private var session: PairingSession { model.pairingSession }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            ZStack {
                if look.isClassic {
                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous).fill(.white)
                } else {
                    Rectangle().fill(.white)
                }
                if let qr = session.qr {
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable().padding(12)
                } else {
                    Image(systemName: "qrcode").font(.system(size: 64, weight: .light)).foregroundStyle(Color.gray.opacity(0.35))
                }
            }
            .frame(width: 184, height: 184)
            .overlay {
                if look.isClassic {
                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous).strokeBorder(Look.ring)
                } else {
                    Rectangle().strokeBorder(Look.line, lineWidth: 1)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                if let pairing = session.pairing {
                    // Steps as the countdown's second turns, until it says Expired; still while the window is not seen
                    // (ui-v0 §7.4, 2026-10-03).
                    if onScreen {
                        TimelineView(ClockSchedule(origins: [pairing.expiresAt], until: pairing.expiresAt)) { context in
                            countdown(pairing, now: context.date)
                        }
                        .id(pairing.expiresAt)   // a new code: a new schedule
                    } else {
                        countdown(pairing, now: Date())
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No Pairing Code").font(.title3.weight(.semibold))
                        Text("Generate a code and scan with iPhone").foregroundStyle(.secondary)
                    }
                }
                if look.isClassic {
                    HStack(spacing: 8) {
                        Button(session.pairing == nil ? "Generate" : "Regenerate") { Task { await session.start(model: model) } }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(returnGenerates ? .defaultAction : nil)
                            .disabled(session.busy)
                        if session.pairing != nil {
                            Button("Copy Link") { session.copyLink() }
                                .help("Copies to this Mac only; clears automatically when the code expires")
                            Button("Copy for Another Mac") { session.copyLink(shared: true) }
                                .help("Copies via Universal Clipboard to another Mac signed in to the same Apple ID")
                        }
                        if session.busy { ProgressView().controlSize(.small) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button(session.pairing == nil ? "Generate" : "Regenerate") { Task { await session.start(model: model) } }
                                .buttonStyle(PixelSettingsButtonStyle(prominent: true))
                                .keyboardShortcut(returnGenerates ? .defaultAction : nil)
                                .disabled(session.busy)
                            if session.pairing != nil {
                                Button("Copy Link") { session.copyLink() }
                                    .help("Copies to this Mac only; clears automatically when the code expires")
                            }
                            if session.busy { ProgressView().controlSize(.small) }
                        }
                        if session.pairing != nil {
                            Button("Copy for Another Mac") { session.copyLink(shared: true) }
                                .help("Copies via Universal Clipboard to another Mac signed in to the same Apple ID")
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private func countdown(_ pairing: Pairing, now: Date) -> some View {
        let left = Countdown.remaining(until: pairing.expiresAt, now: now)
        return VStack(alignment: .leading, spacing: 4) {
            Text(PairingLink.displayCode(pairing.code))
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(left > 0 ? .primary : .tertiary)
            Text(left > 0 ? "Expires in \(Countdown.format(left))" : "Expired")
                .monospacedDigit()
                .foregroundStyle(left > 60 ? Color.secondary : Color.attention)
        }
    }
}
