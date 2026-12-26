import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Restrained, borderless plain-text `Changelog` button placed beside update version/actions (`#5920`).
struct ReleaseChangelogButton: View {
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            Text("Changelog")
                .font(look.isClassic ? .system(size: 12, weight: .medium) : .system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(hovering ? Look.ink : Look.ink2)
                .underline(hovering)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("View release changelog")
    }
}

/// Concise, frameless changelog sheet presenting `notes`, optional publication date, and a plain `View on GitHub` link (`#5920`).
struct ReleaseChangelogSheet: View {
    let version: String
    let notes: String?
    let publishedDate: Date?
    let releaseURL: URL?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @State private var hoveringGitHub = false

    init(state: NodeReleaseUpdate) {
        self.version = state.available ?? state.staged ?? state.current
        self.notes = state.notes
        self.publishedDate = state.publishedDate
        self.releaseURL = state.releaseURL
    }

    init(version: String, notes: String?, publishedDate: Date? = nil, releaseURL: URL? = nil) {
        self.version = version
        self.notes = notes
        self.publishedDate = publishedDate
        self.releaseURL = releaseURL
    }

    private var versionTag: String {
        version.hasPrefix("v") ? version : "v\(version)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            HairRule(color: Look.line)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let notes, !notes.isEmpty {
                        MarkdownBlocks(
                            text: notes,
                            size: Look.prose(look).size,
                            color: Look.ink,
                            lineSpacing: Look.prose(look).lineSpacing,
                            blockSpacing: Look.prose(look).blockSpacing
                        )
                    } else {
                        Text("No release notes included for this release.")
                            .font(.system(size: Look.size(12.5, look)))
                            .foregroundStyle(Look.faint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .background(ThinScrollers())
            }
            if let releaseURL {
                HairRule(color: Look.line)
                HStack(spacing: 8) {
                    Button { NSWorkspace.shared.open(releaseURL) } label: {
                        HStack(spacing: 4) {
                            Text("View on GitHub")
                                .font(look.isClassic ? .system(size: 12, weight: .medium) : .system(size: 11.5, weight: .medium, design: .monospaced))
                                .underline(hoveringGitHub)
                            if look.isClassic {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                            } else {
                                Text("↗").mono(11.5)
                            }
                        }
                        .foregroundStyle(hoveringGitHub ? Look.ink : Look.ink2)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringGitHub = $0 }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 11)
            }
        }
        .frame(width: 540, height: 420)
        .background(Look.panel)
    }

    private var headerBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(look.isClassic ? "What’s New in \(versionTag)" : "CHANGELOG · \(versionTag)")
                .font(look.isClassic ? .system(size: 14, weight: .semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Look.ink)
                .lineLimit(1)
            if let publishedDate {
                Text("·")
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                Text(publishedDate.formatted(date: .abbreviated, time: .omitted))
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Button { dismiss() } label: {
                HStack(spacing: 7) {
                    Text(look.isClassic ? "Esc" : "[ESC]")
                        .mono(Look.size(11, look))
                        .foregroundStyle(Look.faint)
                    LookGlyph(glyph: "×", symbol: "xmark", size: 11.5)
                        .foregroundStyle(Look.ink2)
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
        }
        .padding(.leading, 20)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
    }
}
