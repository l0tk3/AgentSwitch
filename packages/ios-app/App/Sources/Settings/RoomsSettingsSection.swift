import AgentSwitchKit
import SwiftUI

/// 设置 › Rooms: when a member Claude's safeguard flagged goes back (user #2286), as the Mac's room page sets it — kept on
/// the Mac for all its rooms — Wait for Unsent Text (user #4150), not shown for a Mac without it, and Reduce Interruptions
/// (user #5424), global default for channel `@you` mentions. Shown once read, or with what went wrong reading it; not for a Mac before them.
struct RoomsSettingsSection: View {
    @Environment(AppModel.self) private var model
    let holder: RoomSettingsHolder

    var body: some View {
        if !holder.unsupported, holder.settings != nil || holder.problem != nil {
            Section {
                NavigationLink(value: SettingsRoute.safeguardRewind) {
                    LabeledContent("Safeguard Rewind") {
                        if let picked = holder.settings?.safeguardRewind { Text(SafeguardRewindPage.word(picked)) }
                    }
                }
                .disabled(holder.settings == nil)
                if let on = holder.holdForDraft {
                    Toggle("Wait for Unsent Text", isOn: Binding(get: { on }, set: { hold($0) }))
                        .disabled(holder.saving)
                }
            } header: {
                SectionLabel("Rooms")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let on = holder.holdForDraft { Text(RoomSettings.holdSays(on)) }
                    if holder.quietMentions == nil, let problem = holder.problem { Text(problem).foregroundStyle(Theme.failed) }
                }
            }
            if let quiet = holder.quietMentions {
                Section {
                    Toggle("Reduce Interruptions", isOn: Binding(get: { quiet }, set: { setQuiet($0) }))
                        .disabled(holder.saving)
                } header: {
                    SectionLabel("Mentions")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(RoomSettings.quietSays)
                        if let problem = holder.problem { Text(problem).foregroundStyle(Theme.failed) }
                    }
                }
            }
        }
    }

    private func hold(_ on: Bool) {
        // The Mac as it is now (lead #2326).
        guard let call = model.macCall, let mac = model.profile?.fingerprint else {
            #if DEBUG
            if var demo = holder.settings { demo.holdForDraft = on; holder.demo(demo) }
            #endif
            return
        }
        holder.setHoldForDraft(on, on: mac, write: { try await call.api.setHoldForDraft(on) }) { [model] error in model.handle(error, of: call) }
    }

    private func setQuiet(_ on: Bool) {
        guard let call = model.macCall, let mac = model.profile?.fingerprint else {
            #if DEBUG
            if var demo = holder.settings { demo.quietMentions = on; holder.demo(demo) }
            #endif
            return
        }
        holder.setQuietMentions(on, on: mac, write: { try await call.api.setQuietMentions(on) }) { [model] error in model.handle(error, of: call) }
    }
}

/// The two ways a member Claude's safeguard flagged goes back to before the room's message it was answering, each with
/// what it does (the Mac's words); picking one sets it on the Mac.
struct SafeguardRewindPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    let holder: RoomSettingsHolder

    var body: some View {
        LookForm {
            Section {
                ForEach(RoomSettings.SafeguardRewind.allCases, id: \.self) { one in row(one) }
            } footer: {
                if let problem = holder.problem { Text(problem).foregroundStyle(Theme.failed) }
            }
        }
        .navigationTitle("Safeguard Rewind")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ one: RoomSettings.SafeguardRewind) -> some View {
        let on = (holder.setting ?? holder.settings?.safeguardRewind) == one
        return Button { pick(one) } label: {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                if !look.isClassic { Text(on ? "<x>" : "< >").mono(14) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.word(one)).foregroundStyle(.primary)
                    Text(Self.says(one)).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if holder.setting == one {
                    PixelSpinner()
                } else if on, look.isClassic {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // One change at a time; nothing to pick before it is read.
        .disabled(holder.saving || holder.settings == nil)
    }

    private func pick(_ one: RoomSettings.SafeguardRewind) {
        // The Mac and its asking as they are now (lead #2326).
        guard let call = model.macCall, let mac = model.profile?.fingerprint else {
            #if DEBUG
            if var demo = holder.settings { demo.safeguardRewind = one; holder.demo(demo) }
            #endif
            return
        }
        holder.set(one, on: mac, write: { try await call.api.setSafeguardRewind(one) }) { [model] error in model.handle(error, of: call) }
    }

    static func word(_ one: RoomSettings.SafeguardRewind) -> String {
        switch one {
        case .stop: "After Stop"
        case .fallback: "On Fallback"
        }
    }

    /// As the Mac's room page says it.
    static func says(_ one: RoomSettings.SafeguardRewind) -> String {
        switch one {
        case .stop: "群成员的 Claude Code 被 safeguard 拦下这一轮之后，退回到它在回的那条群消息之前，那条消息不再送给它（默认）"
        case .fallback: "群成员的 Claude Code 一因 safeguard 自动换模型，就停下并退回到它在回的那条群消息之前，用换之前的模型接着做；换不了模型的照旧在拦下之后退回"
        }
    }
}
