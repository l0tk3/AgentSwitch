import AgentSwitchMacCore
import SwiftUI

/// The first-run wizard (docs/control-v0.md §6), a sheet on the settings window: Executors → Pair iPhone → Launch → Done.
/// Every step can be passed without doing it; Esc asks before leaving; progress is saved after each step
/// (SettingsNavigation → SetupWizardStore).
struct SetupWizardView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look
    @State private var confirmSkip = false

    static let size = CGSize(width: 640, height: 560)

    private var step: SetupStep { navigation.wizardStep ?? .executors }

    var body: some View {
        VStack(spacing: 0) {
            StepIndicator(current: step)
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 16)
            wizardDivider
            // The window's banner is behind the sheet: a failed action has to show here.
            ErrorBanner()
            VStack(alignment: .leading, spacing: 5) {
                Text(heading)
                    .font(look.isClassic ? .title2.weight(.semibold) : .system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                Text(intro)
                    .font(look.isClassic ? .callout : .system(size: 12, design: .monospaced))
                    .foregroundStyle(Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 6)
            content
                .modifier(WizardFormSurfaceModifier(isClassic: look.isClassic))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            wizardDivider
            buttons
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .frame(width: SetupWizardView.size.width, height: SetupWizardView.size.height)
        .background(look.isClassic ? Color.clear : Look.ground)
        .tint(.brand)
        .interactiveDismissDisabled()
        .confirmationDialog("Skip Setup Guide?", isPresented: $confirmSkip) {
            Button("Skip") { navigation.closeWizard(.skipped, at: step) }
        } message: {
            Text("You can run it again later from Settings › General.")
        }
    }

    @ViewBuilder
    private var wizardDivider: some View {
        if look.isClassic {
            Divider()
        } else {
            Rectangle().fill(Look.line).frame(height: 1)
        }
    }

    // MARK: text

    private var heading: String { step.title }

    private var intro: String {
        switch step {
        case .executors: return "Tasks run through Claude Code, Codex, or OpenCode on this Mac. Install at least one to get started."
        case .pairing: return "Open AgentSwitch on your iPhone and scan this QR code."
        case .launch: return "Choose whether AgentSwitch starts automatically when you sign in."
        case .done: return "Open AgentSwitch on your iPhone to start your first task."
        }
    }

    // MARK: steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .executors: ExecutorsStep()
        case .pairing: PairingStep()
        case .launch: LaunchStep()
        case .done: DoneStep()
        }
    }

    /// Whether the step's goal is met; if not, the forward button offers `Skip Step`.
    private var stepMet: Bool {
        step.isMet(harnesses: model.harnesses, activeDeviceCount: model.activeDevices.count)
    }

    // MARK: buttons

    private var buttons: some View {
        HStack(spacing: 8) {
            if step != .done {
                secondaryButton("Skip Guide") { confirmSkip = true }
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            if step.previous != nil {
                secondaryButton("Back") { navigation.backWizard(from: step) }
            }
            forward
        }
    }

    @ViewBuilder
    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        if look.isClassic {
            Button(title, action: action)
        } else {
            Button(title, action: action).buttonStyle(PixelSettingsButtonStyle())
        }
    }

    @ViewBuilder
    private func prominentButton(_ title: String, action: @escaping () -> Void) -> some View {
        if look.isClassic {
            Button(title, action: action).buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action).buttonStyle(PixelSettingsButtonStyle(prominent: true))
        }
    }

    @ViewBuilder
    private var forward: some View {
        if step == .done {
            prominentButton("Done") { navigation.closeWizard(.completed, at: step) }
                .keyboardShortcut(.defaultAction)
        } else if stepMet {
            prominentButton("Continue") { navigation.advanceWizard(from: step) }
                .keyboardShortcut(.defaultAction)
        } else {
            secondaryButton("Skip Step") { navigation.advanceWizard(from: step) }
                .keyboardShortcut(.defaultAction)
        }
    }
}

private struct WizardFormSurfaceModifier: ViewModifier {
    let isClassic: Bool

    func body(content: Content) -> some View {
        if isClassic {
            // One surface for the whole sheet: grouped cards sit on the sheet's own background.
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}

/// Dual-theme step indicator (`#5855`): Classic circular badges with 2pt tinted progress connectors;
/// Pixel crisp square monospaced badges with 1pt connectors, using dynamic `Look.*`/`Color.*` tokens only.
private struct StepIndicator: View {
    @Environment(\.interfaceLook) private var look
    let current: SetupStep

    var body: some View {
        HStack(spacing: look.isClassic ? 10 : 8) {
            ForEach(SetupStep.allCases) { step in
                if step.previous != nil {
                    connector(completed: step.rawValue <= current.rawValue)
                }
                HStack(spacing: 7) {
                    marker(step)
                    Text(step.title)
                        .font(look.isClassic
                              ? .callout.weight(step == current ? .semibold : .regular)
                              : .system(size: 12, weight: step == current ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(titleColor(for: step))
                }
                .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current.rawValue + 1) of \(SetupStep.allCases.count): \(current.title)")
    }

    private func titleColor(for step: SetupStep) -> Color {
        if step == current { return Look.ink }
        if step.rawValue < current.rawValue { return Look.ink2 }
        return Look.faint
    }

    @ViewBuilder
    private func connector(completed: Bool) -> some View {
        if look.isClassic {
            Capsule()
                .fill(completed ? Color.signal : Look.line)
                .frame(height: 2)
                .frame(minWidth: 16, maxWidth: .infinity)
        } else {
            Rectangle()
                .fill(completed ? Color.signal : Look.line)
                .frame(height: 1)
                .frame(minWidth: 14, maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func marker(_ step: SetupStep) -> some View {
        let isCurrent = step == current
        let isDone = step.rawValue < current.rawValue
        if look.isClassic {
            ZStack {
                if isCurrent {
                    Circle().fill(Color.signal)
                    Text("\(step.rawValue + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(Color.onSignal)
                } else if isDone {
                    Circle().fill(Color.signal.opacity(0.16))
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.signal)
                } else {
                    Circle().strokeBorder(Look.line, lineWidth: 1.5)
                    Text("\(step.rawValue + 1)")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Look.ink2)
                }
            }
            .frame(width: 22, height: 22)
        } else {
            ZStack {
                if isCurrent {
                    Rectangle().fill(Color.signal)
                    Text("\(step.rawValue + 1)")
                        .mono(11, weight: .bold)
                        .foregroundStyle(Color.onSignal)
                } else if isDone {
                    Rectangle().strokeBorder(Color.signal, lineWidth: 1)
                    Text("✓")
                        .mono(11, weight: .bold)
                        .foregroundStyle(Color.signal)
                } else {
                    Rectangle().strokeBorder(Look.line, lineWidth: 1)
                    Text("\(step.rawValue + 1)")
                        .mono(11)
                        .foregroundStyle(Look.ink2)
                }
            }
            .frame(width: 20, height: 20)
        }
    }
}

// MARK: - 1 Executors

private struct ExecutorsStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                ForEach(SetupChecklist.harnessItems(model.harnesses, installJobs: model.harnessInstallJobs)) { SetupItemRow(item: $0) }
            } footer: {
                HStack(alignment: .center, spacing: 10) {
                    Footer("Install executors here, or click Check Again after installing externally.")
                    Button("Check Again") { model.detectEnvironment() }
                        .controlSize(.small)
                        .disabled(model.detecting)
                        .fixedSize()
                }
            }
        }
        .settingsForm()
    }
}

// MARK: - 2 Pair iPhone

private struct PairingStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.remoteEnabled {
            EmptyPage(title: "iPhone Off", symbol: "iphone.slash", message: "Turn on remote access to pair and use AgentSwitch on iPhone.") {
                Button("Turn On") { model.setRemoteAccess(true) }
            }
        } else if !model.daemonReady {
            EmptyPage(title: "Service Not Ready", symbol: "hourglass", message: model.daemonLine.text)
        } else {
            Form {
                Section {
                    PairingCodeView(returnGenerates: false)
                } footer: {
                    Footer("Pairing codes expire in 5 minutes and can only be used once.")
                }
                if !model.activeDevices.isEmpty {
                    Section {
                        Label("Paired · \(model.activeDevices.map(\.name).joined(separator: ", "))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.ok)
                    }
                }
                if let problem = model.pairingSession.problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention).textSelection(.enabled)
                    }
                }
            }
            .settingsForm()
            // A code right away when no phone is paired yet: the user came here to scan one.
            .task {
                let session = model.pairingSession
                if model.activeDevices.isEmpty && session.pairing == nil && !session.busy { await session.start(model: model) }
            }
        }
    }
}

// MARK: - 3 Launch

private struct LaunchStep: View {
    var body: some View {
        Form {
            Section {
                LoginItemRows()
            }
        }
        .settingsForm()
    }
}

// MARK: - 4 Done

private struct DoneStep: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation

    static let examples = [
        "Check why ~/Projects/blog failed to build",
        "Turn this week’s commits into release notes",
        "Add installation steps to the README",
    ]

    var body: some View {
        Form {
            Section {
                ForEach(DoneStep.examples, id: \.self) { example in
                    Text("“\(example)”")
                }
            } header: {
                SectionLabel("Examples")
            }
            if model.setupUnmet > 0 {
                Section {
                    HStack(spacing: 8) {
                        StatusDot(level: .warning)
                        Text("Setup: \(model.setupUnmet) Left")
                        Spacer(minLength: 8)
                        Button("View") {
                            navigation.closeWizard(.completed, at: .done)
                            navigation.tab = .environment
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                } footer: {
                    Footer("You can finish the remaining items in Settings › Environment.")
                }
            }
        }
        .settingsForm()
    }
}
