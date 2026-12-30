import AgentSwitchLive
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Crisp flat 1–2 tone Pixel Design System v3 icon view shared by iOS App, Dynamic Island, Live Activity, and Widgets.
///
/// Snaps every pixel cell to an exact integer number of physical screen pixels (`displayScale`) so edges never blur.
/// - `#` cells draw at 100% of `color` (or current `.foregroundStyle` when `color == nil`).
/// - `:` cells draw at 42% of `color` (secondary ink tier).
public struct PixelIconView: View {
    public let icon: PixelIcon
    public var tier: PixelIcon.Tier
    public var cell: CGFloat?
    public var color: Color?
    @Environment(\.displayScale) private var scale

    public init(icon: PixelIcon, tier: PixelIcon.Tier = .inline, cell: CGFloat? = nil, color: Color? = nil) {
        self.icon = icon
        self.tier = tier
        self.cell = cell
        self.color = color
    }

    private var snappedCell: CGFloat {
        if let cell { return CGFloat(PixelIcon.cell(scale: Double(scale), points: Double(cell))) }
        return CGFloat(PixelIcon.cell(scale: Double(scale), points: tier.targetPoints))
    }

    public var body: some View {
        let px = snappedCell
        let w = CGFloat(icon.width) * px
        let h = CGFloat(icon.height) * px
        Canvas { ctx, _ in
            let primary: GraphicsContext.Shading = color.map { .color($0) } ?? .foreground
            let secondary: GraphicsContext.Shading = color.map { .color($0.opacity(0.42)) } ?? .foreground
            var primaryPath = Path()
            var secondaryPath = Path()
            for c in icon.cells {
                let rect = CGRect(x: CGFloat(c.x) * px, y: CGFloat(c.y) * px, width: px, height: px)
                if c.primary { primaryPath.addRect(rect) } else { secondaryPath.addRect(rect) }
            }
            ctx.fill(primaryPath, with: primary)
            if !secondaryPath.isEmpty {
                if color != nil {
                    ctx.fill(secondaryPath, with: secondary)
                } else {
                    ctx.drawLayer { layer in
                        layer.opacity = 0.42
                        layer.fill(secondaryPath, with: .foreground)
                    }
                }
            }
        }
        .frame(width: w, height: h)
        .accessibilityHidden(true)
    }
}

#if canImport(UIKit)
public extension PixelIcon {
    /// Renders a razor-sharp `UIImage` for UIKit surfaces (e.g. `UITabBarItem` in `TabView`) with exact physical pixel snapping.
    @MainActor
    func uiImage(tier: PixelIcon.Tier = .nav, cell: CGFloat? = nil, color: UIColor, scale: CGFloat = 3.0) -> UIImage {
        let target = Double(cell ?? CGFloat(tier.targetPoints))
        let px = CGFloat(PixelIcon.cell(scale: Double(scale), points: target))
        let size = CGSize(width: CGFloat(width) * px, height: CGFloat(height) * px)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let secondary = color.withAlphaComponent(color.cgColor.alpha * 0.42)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.setShouldAntialias(false)
            for c in cells {
                (c.primary ? color : secondary).setFill()
                ctx.fill(CGRect(x: CGFloat(c.x) * px, y: CGFloat(c.y) * px, width: px, height: px))
            }
        }.withRenderingMode(.alwaysOriginal)
    }
}
#endif
