import NookApp
import SwiftUI

/// Header glyph matching the framework settings button (`HeaderIcon`): same size,
/// hover chip, stroke, and idle / hover / active palette.
struct GuardHeaderIcon: View {
    let systemName: String
    var isActive = false
    var activeColor: Color? = nil
    var help: String
    var accessibilityLabel: String
    var action: () -> Void

    @Environment(\.nookResolvedTheme) private var theme
    @Environment(\.nookChromeTypography) private var typography
    @Environment(\.nookChromeMetrics) private var metrics
    @State private var isHovering = false

    var body: some View {
        let chip = RoundedRectangle(cornerRadius: metrics.headerIconCornerRadius, style: .continuous)
        Button(action: action) {
            Image(systemName: systemName)
                .font(typography.headerIcon)
                .foregroundStyle(foreground)
                .frame(width: metrics.headerIconSize, height: metrics.headerIconSize)
                .background(isHovering ? theme.subtleFill : .clear, in: chip)
                .overlay(
                    chip.stroke(isHovering ? theme.subtleStroke : .clear, lineWidth: metrics.headerIconStrokeWidth)
                )
                .contentShape(chip)
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var foreground: Color {
        if isActive { return activeColor ?? theme.accent }
        return isHovering ? theme.primaryLabel.opacity(metrics.headerIconHoverLabelOpacity) : theme.headerInactiveIcon
    }
}
