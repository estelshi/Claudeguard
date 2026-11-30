import AppKit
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
        .guardQuickTooltip(help, isHovering: isHovering)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var foreground: Color {
        if isActive { return activeColor ?? theme.accent }
        return isHovering ? theme.primaryLabel.opacity(metrics.headerIconHoverLabelOpacity) : theme.headerInactiveIcon
    }
}

/// Settings gear in the product header. Filled while the 设置 page is open.
struct GuardSettingsHeaderButton: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.nookChromeActions) private var actions

    var body: some View {
        GuardHeaderIcon(
            systemName: appState.isSettingsView ? "gearshape.fill" : "gearshape",
            isActive: appState.isSettingsView,
            help: "设置",
            accessibilityLabel: "设置"
        ) {
            actions.toggleSettings()
        }
    }
}

/// A dark tooltip that appears after 0.2s of hover, instead of the slower
/// system `.help()` delay. Drawn in a non-activating panel so the header
/// does not clip it.
struct GuardQuickTooltipModifier: ViewModifier {
    let text: String
    var isHovering: Bool?

    @State private var localHovering = false

    func body(content: Content) -> some View {
        let hovering = isHovering ?? localHovering
        content
            .onHover { if isHovering == nil { localHovering = $0 } }
            .overlay {
                GuardQuickTooltipAnchor(text: text, isHovering: hovering && !text.isEmpty)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    /// Header / icon tooltip with a 0.2s delay. Pass `isHovering` when the
    /// view already tracks hover; otherwise the modifier tracks it itself.
    func guardQuickTooltip(_ text: String, isHovering: Bool? = nil) -> some View {
        modifier(GuardQuickTooltipModifier(text: text, isHovering: isHovering))
    }
}

private struct GuardQuickTooltipAnchor: NSViewRepresentable {
    var text: String
    var isHovering: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.anchor = view
        context.coordinator.update(text: text, isHovering: isHovering)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class Coordinator {
        weak var anchor: NSView?
        private var timer: Timer?
        private var panel: NSPanel?
        private var shownText: String?
        private var pendingText: String?

        func update(text: String, isHovering: Bool) {
            if !isHovering || text.isEmpty {
                timer?.invalidate()
                timer = nil
                pendingText = nil
                hide()
                return
            }
            if panel?.isVisible == true {
                if shownText != text, let panel {
                    apply(text, to: panel)
                    shownText = text
                }
                position()
                return
            }
            // SwiftUI may refresh the representable every frame of hover;
            // do not restart the 0.2s delay if the same tip is already pending.
            if timer != nil, pendingText == text { return }
            timer?.invalidate()
            pendingText = text
            let timer = Timer(timeInterval: 0.2, repeats: false) { [weak self] _ in
                self?.pendingText = nil
                self?.timer = nil
                self?.show(text)
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        func invalidate() {
            timer?.invalidate()
            timer = nil
            pendingText = nil
            hide()
        }

        private func show(_ text: String) {
            guard anchor?.window != nil else { return }
            let tip = panel ?? makePanel()
            panel = tip
            apply(text, to: tip)
            shownText = text
            position()
            tip.orderFront(nil)
        }

        private func hide() {
            panel?.orderOut(nil)
            shownText = nil
        }

        private func makePanel() -> NSPanel {
            let tip = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 80, height: 28),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            tip.isFloatingPanel = true
            tip.level = .popUpMenu
            tip.hidesOnDeactivate = false
            tip.isOpaque = false
            tip.backgroundColor = .clear
            tip.hasShadow = true
            tip.ignoresMouseEvents = true
            tip.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            tip.contentView = TooltipChrome()
            return tip
        }

        private func apply(_ text: String, to tip: NSPanel) {
            guard let chrome = tip.contentView as? TooltipChrome else { return }
            chrome.setText(text)
            tip.setContentSize(chrome.fittingSize)
        }

        private func position() {
            guard let anchor, let window = anchor.window, let panel else { return }
            let local = anchor.convert(anchor.bounds, to: nil)
            let screen = window.convertToScreen(local)
            var frame = panel.frame
            frame.origin.x = screen.midX - frame.width / 2
            frame.origin.y = screen.minY - 6 - frame.height
            if let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
                if frame.minX < visible.minX + 4 { frame.origin.x = visible.minX + 4 }
                if frame.maxX > visible.maxX - 4 { frame.origin.x = visible.maxX - 4 - frame.width }
                if frame.minY < visible.minY + 4 {
                    frame.origin.y = screen.maxY + 6
                }
            }
            panel.setFrame(frame, display: true)
        }
    }
}

/// Dark rounded tooltip chrome, matching the product cards.
private final class TooltipChrome: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 23 / 255, green: 24 / 255, blue: 28 / 255, alpha: 1).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        label.font = .systemFont(ofSize: 11)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3
        label.backgroundColor = .clear
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setText(_ text: String) {
        label.stringValue = text
        let maxWidth: CGFloat = 240
        let size = label.sizeThatFits(NSSize(width: maxWidth, height: 200))
        let width = min(max(size.width, 20), maxWidth)
        label.frame = NSRect(x: 8, y: 5, width: width, height: size.height)
        frame.size = NSSize(width: width + 16, height: size.height + 10)
    }

    override var fittingSize: NSSize { frame.size }
}
