import AgentSwitchMacCore
import SwiftUI

/// Across the main window under the bar while a newer release is offered (lead #3512, user #3522): what it is and how
/// far, `Update…` (downloaded and verified by this Mac's service, then installed once the user confirms), `Skip This
/// Version` (quiet until a newer one), `Don't Remind Me` (the looking off, Settings › General › App Updates turns it on).
struct UpdateStrip: View {
    let releases: ReleaseUpdates

    static let height: CGFloat = 24

    var body: some View {
        if let line = releases.line {
            HStack(spacing: 8) {
                if line.busy {
                    BrailleSpinner()
                } else {
                    PixelSprite(rows: PixelArt.square, pixel: 2, color: line.bad ? .failed : .signal)
                }
                Text(line.text)
                    .foregroundStyle(line.bad ? Color.failed : Look.ink2)
                    .truncationMode(.middle)
                    .help(line.text)
                Spacer(minLength: 12)
                if line.busy, releases.state?.phase == "downloading" {
                    ReleaseProgressBar(progress: line.progress, height: 4)
                        .frame(width: 96)
                        .layoutPriority(1)
                } else if !line.busy {
                    Button { releases.update() } label: { BracketLabel(word: releases.readyToInstall ? "Install…" : "Update…") }
                        .buttonStyle(BracketButtonStyle(role: .primary, size: 12))
                        .disabled(!line.actionable || releases.busy)
                        .layoutPriority(1)
                    Button { releases.skip() } label: { BracketLabel(word: "Skip This Version") }
                        .buttonStyle(BracketButtonStyle(size: 12))
                        .layoutPriority(1)
                    Button { releases.dontRemind() } label: { BracketLabel(word: "Don't Remind Me") }
                        .buttonStyle(BracketButtonStyle(size: 12))
                        .help("以后不再提示，可以在 设置 › General › App Updates 里再打开")
                        .layoutPriority(1)
                }
            }
            .mono(12)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .background(Color.signal.opacity(0.07))
        }
    }
}
