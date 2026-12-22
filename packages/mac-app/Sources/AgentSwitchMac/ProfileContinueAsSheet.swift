import AgentSwitchMacCore
import SwiftUI

/// `Continue Terminals As` (user #3702/#3704: 批量 Continue As): every terminal of one profile goes on under another.
/// First what would move and what stays and why, as the service lists it; once confirmed, the service moves them one
/// after the other and answers when all are done; then how each went. A failed one keeps its old terminal.
struct ProfileContinueAsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    @Environment(\.dismiss) private var dismiss
    let target: ProfileContinueAsTarget

    private enum Step {
        case listing
        case listed(ContinueAsPlan)
        case moving(Int)
        case done([ContinueAsResult])
    }
    @State private var step = Step.listing
    @State private var problem: String?

    private var client: DaemonClient { model.client(on: profileNodeID) }
    private var moving: Bool { if case .moving = step { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            content
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            buttons
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(moving)
        .task { await list() }
    }

    private var title: String {
        if case .listed(let plan) = step, !plan.moves.isEmpty { return ContinueAsWords.title(count: plan.moves.count, to: target.to.name) }
        return "Continue \(target.from.name) Terminals As \(target.to.name)"
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .listing:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在列出 \(target.from.name) 下的终端").foregroundStyle(.secondary) }
        case .listed(let plan):
            if plan.moves.isEmpty && plan.skipped.isEmpty {
                if problem == nil { Text("\(target.from.name) 下没有开着的\(target.agent.title)终端").foregroundStyle(.secondary) }
            } else {
                FitScroll {
                    VStack(alignment: .leading, spacing: 10) {
                        if !plan.moves.isEmpty { group("Will Continue", plan.moves.map { ($0.id, $0.name, nil) }) }
                        if !plan.skipped.isEmpty { group("Stays", plan.skipped.map { ($0.id, $0.name, $0.reason) }) }
                    }
                }
                if !plan.moves.isEmpty {
                    Text(plan.confirm).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("没有现在就能切换的终端，等它们停下再试").font(.callout).foregroundStyle(.secondary)
                }
            }
        case .moving(let count):
            HStack(alignment: .top, spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在切换 \(count) 个终端，一个起来了再换下一个，每个可能要十几秒").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .done(let results):
            Text(ContinueAsWords.summary(results)).fixedSize(horizontal: false, vertical: true)
            FitScroll {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(results, id: \.id) { result in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: result.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(result.ok ? Color.green : Color.red)
                                .accessibilityLabel(result.ok ? "Continued" : "Not Continued")
                            Text(result.name).lineLimit(1).truncationMode(.middle).help(result.name)
                            if let error = result.error, !result.ok {
                                Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    private func group(_ label: String, _ rows: [(id: String, name: String, why: String?)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(label) · \(rows.count)").font(.caption).foregroundStyle(.secondary)
            ForEach(rows, id: \.id) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                    if let why = row.why { Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.callout)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            switch step {
            case .listing:
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            case .listed(let plan):
                if problem != nil { Button("Retry") { Task { await list() } } }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if !plan.moves.isEmpty {
                    Button("Continue") { move(plan) }.keyboardShortcut(.defaultAction)
                }
            case .moving:
                // Nothing to stop it with: the service goes on with the batch whether this waits or not.
                EmptyView()
            case .done:
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func list() async {
        problem = nil
        step = .listing
        do {
            step = .listed(try await client.continueAsPlan(harness: target.agent.id, from: target.from.id, to: target.to.id))
        } catch {
            problem = (error as? DaemonError)?.reason ?? error.localizedDescription
            step = .listed(ContinueAsPlan(moves: [], skipped: [], confirm: ""))
        }
    }

    private func move(_ plan: ContinueAsPlan) {
        let client = client, target = target, ids = plan.moves.map(\.id)
        problem = nil
        step = .moving(ids.count)
        // Panes showing them are left as they are while the batch runs (the old terminals go one by one).
        TerminalsModel.continuing(ids)
        Task {
            // Let go however it ends (review #3736): an answer, an error, a timeout, the sheet gone meanwhile.
            var moved: [String: String] = [:]
            defer { TerminalsModel.continued(moved, of: ids) }
            do {
                let results = try await client.continueAs(harness: target.agent.id, from: target.from.id, to: target.to.id, ids: ids)
                moved = Dictionary(results.compactMap { r in r.ok ? r.terminal.map { (r.id, $0) } : nil }) { a, _ in a }
                step = .done(results)
            } catch {
                // The batch may still be going on in the service (a call that timed out): the list says where it is.
                let why = (error as? DaemonError)?.reason ?? error.localizedDescription
                await list()
                guard problem == nil else { return }
                if case .listed(let now) = step, now.moves.isEmpty, now.skipped.isEmpty {
                    problem = "当前清单为空，没收到逐项结果（\(why)）"
                } else {
                    problem = "没收到逐项结果（\(why)），上面是 \(target.from.name) 下现在还剩的终端"
                }
            }
        }
    }
}

/// A list as tall as it is, up to `most`, scrolling past that: every row can be read, the sheet stays on the screen.
struct FitScroll<Content: View>: View {
    var most: CGFloat = 280
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 1

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(height: min(max(height, 1), most))
    }
}
