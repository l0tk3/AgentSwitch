import AgentSwitchKit
import SwiftUI

/// Secondary Settings page for seasonal themes (`Settings › Appearance › Holiday Themes`, `#5564`):
/// - Holiday banner card
/// - Auto-Enable on Holidays toggle (`holiday.auto`, default ON)
/// - Extensible Active Holiday picker (`Off`, `Christmas`, ...)
/// - Decorations Only toggle (`holiday.decorationsOnly`: overlay seasonal decor on user's Light/Dark palette)
struct HolidayThemesView: View {
    @AppStorage(HolidayTheme.autoKey) private var autoEnabled = true
    @AppStorage(HolidayTheme.activeKey) private var activeRaw = HolidayTheme.none.rawValue
    @AppStorage(HolidayTheme.decorationsOnlyKey) private var decorationsOnly = false
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paletteSignature) private var paletteSignature

    private var autoBinding: Binding<Bool> {
        Binding(
            get: { autoEnabled },
            set: { next in
                autoEnabled = next
                if next { HolidaySchedule.reconcile() }
            }
        )
    }

    var body: some View {
        let _ = paletteSignature
        LookForm {
            Section {
                bannerCard
            }
            Section {
                Toggle("Auto-Enable on Holidays", isOn: autoBinding)
            } header: {
                SectionLabel("Schedule")
            } footer: {
                Text("Automatically activates on holiday dates (Christmas Dec 25, New Year's Day Dec 31 20:00 – Jan 2) and restores your palette afterward. Manual switches are always respected.")
            }
            Section {
                ForEach(HolidayTheme.allCases) { holiday in
                    holidayRow(holiday)
                }
            } header: {
                SectionLabel("Active Holiday")
            }
            Section {
                Toggle("Decorations Only", isOn: $decorationsOnly)
            } header: {
                SectionLabel("Color Behavior")
            } footer: {
                Text("Keep your chosen Light & Dark color palettes and only add seasonal decorations and avatar accents.")
            }
        }
        .navigationTitle("Holiday Themes")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var bannerCard: some View {
        let dark = scheme == .dark
        let showNewYear = activeHoliday.isNewYear || (activeHoliday == .none && HolidayTheme.newYear.isWindow())
        let dots = showNewYear
            ? (dark ? NewYearPalette.charmsDarkRGB : NewYearPalette.charmsLightRGB)
            : (dark ? ChristmasPalette.bulbsDarkRGB : ChristmasPalette.bulbsLightRGB)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ForEach(0..<10, id: \.self) { idx in
                    let color = Color(uiColor: UIColor(rgb: dots[idx % dots.count]))
                    if showNewYear {
                        Image(systemName: idx % 2 == 0 ? "sparkle" : "circle.fill")
                            .font(.system(size: idx % 2 == 0 ? 8 : 5, weight: .semibold))
                            .foregroundStyle(color)
                            .frame(width: 8, height: 8)
                    } else if look.isClassic {
                        Circle().fill(color).frame(width: 6, height: 6)
                    } else {
                        Rectangle().fill(color).frame(width: 5, height: 5)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(showNewYear ? "New Year's Day Edition" : "Christmas Edition")
                        .font(look.isClassic ? .headline : .system(size: 15, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                    Text(showNewYear
                        ? "Aerial fireworks, champagne garland, avatar starlight & midnight gold palette"
                        : "Snowfall, fairy lights, Santa hats & festive palette")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                }
                Spacer(minLength: 8)
                Image(systemName: showNewYear ? "sparkles" : "snowflake")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.signal)
            }
        }
        .padding(.vertical, 4)
    }

    private func holidayRow(_ holiday: HolidayTheme) -> some View {
        let selected = activeHoliday == holiday
        return Button {
            HolidaySchedule.userChose(holiday)
            activeRaw = holiday.rawValue
        } label: {
            HStack(alignment: .center, spacing: Theme.Space.s) {
                if !look.isClassic {
                    Text(selected ? "<x>" : "< >").mono(14).foregroundStyle(selected ? Theme.signal : Theme.secondaryInk)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(holiday.displayName)
                        .foregroundStyle(Theme.ink)
                    Text(holiday.subtitle)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                }
                Spacer(minLength: 8)
                if selected, look.isClassic {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.signal)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
