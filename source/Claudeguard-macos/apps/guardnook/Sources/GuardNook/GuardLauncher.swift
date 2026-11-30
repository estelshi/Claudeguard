import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A compact launcher for the tools used with this panel: user-pinned apps plus
/// a short suggested list (only those actually installed). Not a dump of
/// /Applications. Pins persist in UserDefaults and are resolved by bundle id
/// first, then by saved path.
@MainActor
final class GuardLauncher: ObservableObject {
    static let shared = GuardLauncher()
    static let defaultsKey = "guardnook.launcher.pinned"

    @Published private(set) var pinned: [Pinned] = []
    @Published var query = ""

    struct Pinned: Codable, Equatable, Identifiable {
        var bundleIdentifier: String?
        var path: String?

        var id: String { bundleIdentifier ?? path ?? UUID().uuidString }
    }

    struct AppItem: Identifiable {
        var id: String
        var name: String
        var url: URL
        var icon: NSImage
        var pinned: Bool
        var running: Bool
    }

    private struct Suggested {
        var name: String
        var bundleIdentifier: String
        var paths: [String]
    }

    /// Installed apps that are useful beside this panel. Shown only when found.
    private static let suggested: [Suggested] = [
        Suggested(name: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop",
                  paths: ["/Applications/Claude.app"]),
        Suggested(name: "ChatGPT", bundleIdentifier: "com.openai.chat",
                  paths: ["/Applications/ChatGPT.app"]),
        Suggested(name: "Cursor", bundleIdentifier: "com.todesktop.230313mzl4w4u92",
                  paths: ["/Applications/Cursor.app"]),
        Suggested(name: "Visual Studio Code", bundleIdentifier: "com.microsoft.VSCode",
                  paths: ["/Applications/Visual Studio Code.app"]),
        Suggested(name: "Zed", bundleIdentifier: "dev.zed.Zed",
                  paths: ["/Applications/Zed.app"]),
        Suggested(name: "Warp", bundleIdentifier: "dev.warp.Warp-Stable",
                  paths: ["/Applications/Warp.app"]),
        Suggested(name: "iTerm", bundleIdentifier: "com.googlecode.iterm2",
                  paths: ["/Applications/iTerm.app"]),
        Suggested(name: "Terminal", bundleIdentifier: "com.apple.Terminal",
                  paths: ["/System/Applications/Utilities/Terminal.app"]),
        Suggested(name: "Clash Verge", bundleIdentifier: "io.github.clash-verge-rev.clash-verge-rev",
                  paths: ["/Applications/Clash Verge.app", "/Applications/Clash Verge Rev.app"]),
    ]

    private init() {
        pinned = Self.load()
    }

    func refresh() {
        pinned = Self.load()
    }

    func pinnedItems() -> [AppItem] {
        pinned.compactMap { resolve($0, pinned: true) }
    }

    func suggestedItems() -> [AppItem] {
        let pinnedIDs = Set(pinnedItems().map(\.id))
        return Self.suggested.compactMap { hint in
            guard let url = locate(bundleIdentifier: hint.bundleIdentifier, paths: hint.paths) else { return nil }
            let item = makeItem(url: url, bundleIdentifier: hint.bundleIdentifier, pinned: false)
            return pinnedIDs.contains(item.id) ? nil : item
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func visiblePinned() -> [AppItem] { filter(pinnedItems()) }
    func visibleSuggested() -> [AppItem] { filter(suggestedItems()) }

    func pin(_ item: AppItem) {
        guard !pinned.contains(where: { $0.id == item.id || $0.path == item.url.path }) else { return }
        let entry = Pinned(bundleIdentifier: bundleID(of: item.url), path: item.url.path)
        if entry.bundleIdentifier == nil && entry.path == nil { return }
        pinned.append(entry)
        save()
    }

    func unpin(_ item: AppItem) {
        pinned.removeAll { pin in
            pin.id == item.id || pin.path == item.url.path || pin.bundleIdentifier == bundleID(of: item.url)
        }
        save()
    }

    func add(url: URL) {
        let item = makeItem(url: url, bundleIdentifier: bundleID(of: url), pinned: false)
        pin(item)
    }

    func launch(_ item: AppItem) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: item.url, configuration: configuration) { _, error in
            if let error {
                Task { @MainActor in
                    GuardLogModel.shared.record(.application, .error, "无法打开应用", detail: error.localizedDescription)
                }
            }
        }
    }

    func pickApplication(holding: Binding<Bool>) {
        let panel = NSOpenPanel()
        panel.title = "选择要加入启动器的应用"
        panel.prompt = "添加"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        NSApp.activate(ignoringOtherApps: true)
        holding.wrappedValue = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                holding.wrappedValue = false
                guard response == .OK, let self else { return }
                for url in panel.urls { self.add(url: url) }
            }
        }
    }

    // MARK: - Resolve

    private func filter(_ items: [AppItem]) -> [AppItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    private func resolve(_ pin: Pinned, pinned: Bool) -> AppItem? {
        guard let url = locate(bundleIdentifier: pin.bundleIdentifier, paths: pin.path.map { [$0] } ?? []) else {
            return nil
        }
        return makeItem(url: url, bundleIdentifier: pin.bundleIdentifier ?? bundleID(of: url), pinned: pinned)
    }

    private func locate(bundleIdentifier: String?, paths: [String]) -> URL? {
        if let bundleIdentifier, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return url
        }
        for path in paths {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    private func makeItem(url: URL, bundleIdentifier: String?, pinned: Bool) -> AppItem {
        let identifier = bundleIdentifier ?? bundleID(of: url) ?? url.path
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 36, height: 36)
        let running: Bool = {
            if let identifier = bundleIdentifier ?? bundleID(of: url) {
                return !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
            }
            return false
        }()
        return AppItem(
            id: identifier,
            name: FileManager.default.displayName(atPath: url.path),
            url: url,
            icon: icon,
            pinned: pinned,
            running: running
        )
    }

    private func bundleID(of url: URL) -> String? {
        Bundle(url: url)?.bundleIdentifier
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pinned) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func load() -> [Pinned] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([Pinned].self, from: data)) ?? []
    }
}

struct GuardLauncherButton: View {
    @ObservedObject private var launcher = GuardLauncher.shared
    @State private var showing = false
    @State private var picking = false

    var body: some View {
        GuardHeaderIcon(
            systemName: "square.grid.2x2",
            isActive: showing,
            help: "启动应用",
            accessibilityLabel: "启动应用"
        ) {
            showing.toggle()
        }
        .popover(isPresented: $showing, arrowEdge: .top) {
            GuardLauncherPopover(picking: $picking)
                .preferredColorScheme(.dark)
        }
        .nookKeepsExpanded(while: holdsPanel)
    }

    private var holdsPanel: Binding<Bool> {
        Binding(
            get: { showing || picking },
            set: { open in
                if !open {
                    showing = false
                    picking = false
                }
            }
        )
    }
}

private struct GuardLauncherPopover: View {
    @ObservedObject private var launcher = GuardLauncher.shared
    @Binding var picking: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let pinned = launcher.visiblePinned()
        let suggested = launcher.visibleSuggested()
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("启动应用")
                    .font(GuardFont.sectionTitle)
                    .foregroundStyle(GuardInk.primary)
                Spacer()
                Button {
                    launcher.pickApplication(holding: $picking)
                } label: {
                    Image(systemName: "plus")
                        .font(GuardFont.make(11, .semibold))
                }
                .buttonStyle(GuardCircleButtonStyle(size: 24))
                .help("添加应用")
                .accessibilityLabel("添加应用")
            }

            TextField("搜索", text: $launcher.query)
                .guardField()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if pinned.isEmpty && suggested.isEmpty {
                        Text(launcher.query.isEmpty
                             ? "把常用应用加到这里。点右上角加号选择要启动的应用。"
                             : "没有匹配的应用。")
                            .font(GuardFont.body)
                            .foregroundStyle(GuardInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 8)
                    }

                    if !pinned.isEmpty {
                        section("常用", items: pinned)
                    }
                    if !suggested.isEmpty {
                        section("建议", items: suggested)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .frame(width: 280)
        .frame(maxHeight: 360, alignment: .top)
        .background(GuardInk.panelTop)
        .presentationBackground(GuardInk.panelTop)
        .onAppear {
            launcher.refresh()
            launcher.query = ""
        }
    }

    @ViewBuilder
    private func section(_ title: String, items: [GuardLauncher.AppItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(GuardFont.meta)
                .foregroundStyle(GuardInk.tertiary)
            ForEach(items) { item in
                HStack(spacing: 4) {
                    Button {
                        launcher.launch(item)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(nsImage: item.icon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(GuardFont.label)
                                    .foregroundStyle(GuardInk.primary)
                                    .lineLimit(1)
                                if item.running {
                                    Text("已打开")
                                        .font(GuardFont.meta)
                                        .foregroundStyle(GuardInk.tertiary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开\(item.name)")
                    Button {
                        if item.pinned { launcher.unpin(item) } else { launcher.pin(item) }
                    } label: {
                        Image(systemName: item.pinned ? "star.fill" : "star")
                            .font(GuardFont.make(10, .semibold))
                            .foregroundStyle(item.pinned ? GuardInk.warning : GuardInk.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.pinned ? "取消置顶" : "置顶")
                    .accessibilityLabel(item.pinned ? "取消置顶" : "置顶")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contextMenu {
                    if item.pinned {
                        Button("取消置顶") { launcher.unpin(item) }
                    } else {
                        Button("置顶") { launcher.pin(item) }
                    }
                }
            }
        }
    }
}
