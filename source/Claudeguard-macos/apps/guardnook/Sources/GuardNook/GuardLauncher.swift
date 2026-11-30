import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A launcher: user-pinned apps at the top, then every installed
/// application scanned from the usual application folders. Pins persist in
/// UserDefaults. Each time the popover opens, the folders are scanned again
/// off the main thread and the list is replaced when the scan finishes.
@MainActor
final class GuardLauncher: ObservableObject {
    static let shared = GuardLauncher()
    static let defaultsKey = "guardnook.launcher.pinned"

    @Published private(set) var pinned: [Pinned] = []
    @Published private(set) var installed: [AppItem] = []
    @Published private(set) var isScanning = false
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
        var section: String
        var sortKey: String
    }

    struct LetterGroup: Identifiable {
        var letter: String
        var items: [AppItem]
        var id: String { letter }
    }

    private var scanGeneration = 0

    private init() {
        pinned = Self.load()
    }

    /// Reload pins and start a fresh disk scan. Safe to call on every open.
    func rescan() {
        pinned = Self.load()
        scanGeneration += 1
        let generation = scanGeneration
        let pins = pinned
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let found = Self.scanDisk()
            await MainActor.run {
                guard generation == self.scanGeneration else { return }
                self.installed = found.map { self.makeItem(from: $0, pinned: pins) }
                self.isScanning = false
            }
        }
    }

    func pinnedItems() -> [AppItem] {
        pinned.compactMap { resolve($0) }
    }

    func visiblePinned() -> [AppItem] { filter(pinnedItems()) }

    /// Full inventory minus apps already shown in 常用, grouped by first letter.
    func visibleGroups() -> [LetterGroup] {
        let pinnedIDs = Set(pinnedItems().map(\.id))
        let items = filter(installed.filter { !pinnedIDs.contains($0.id) })
        var buckets: [(letter: String, items: [AppItem])] = []
        var index: [String: Int] = [:]
        for item in items.sorted(by: Self.displayOrder) {
            if let existing = index[item.section] {
                buckets[existing].items.append(item)
            } else {
                index[item.section] = buckets.count
                buckets.append((item.section, [item]))
            }
        }
        buckets.sort { a, b in Self.sectionOrder(a.letter, b.letter) }
        return buckets.map { LetterGroup(letter: $0.letter, items: $0.items) }
    }

    func pin(_ item: AppItem) {
        guard !pinned.contains(where: { $0.id == item.id || $0.path == item.url.path }) else { return }
        let entry = Pinned(bundleIdentifier: bundleID(of: item.url), path: item.url.path)
        if entry.bundleIdentifier == nil && entry.path == nil { return }
        pinned.append(entry)
        save()
        applyPinnedFlags()
    }

    func unpin(_ item: AppItem) {
        pinned.removeAll { pin in
            pin.id == item.id || pin.path == item.url.path || pin.bundleIdentifier == bundleID(of: item.url)
        }
        save()
        applyPinnedFlags()
    }

    func add(url: URL) {
        pin(makeItem(from: ScannedApp(url: url), pinned: pinned))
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

    // MARK: - Scan

    /// Folders walked on each open. Hidden files are skipped; `.app` bundles
    /// are collected and not descended into, up to a modest depth.
    /// Built inside the nonisolated scan so the walk does not touch main-actor state.
    nonisolated private static func scanRoots() -> [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true),
        ]
    }

    private struct ScannedApp: Sendable {
        var id: String
        var name: String
        var path: String
        var bundleIdentifier: String?

        init(id: String, name: String, path: String, bundleIdentifier: String?) {
            self.id = id
            self.name = name
            self.path = path
            self.bundleIdentifier = bundleIdentifier
        }

        init(url: URL) {
            let identifier = Bundle(url: url)?.bundleIdentifier
            self.id = identifier ?? url.path
            self.name = FileManager.default.displayName(atPath: url.path)
            self.path = url.path
            self.bundleIdentifier = identifier
        }

        var url: URL { URL(fileURLWithPath: path) }
    }

    nonisolated private static func scanDisk() -> [ScannedApp] {
        var seen = Set<String>()
        var found: [ScannedApp] = []
        let fm = FileManager.default
        for root in scanRoots() {
            guard fm.fileExists(atPath: root.path) else { continue }
            collect(from: root, depth: 0, into: &found, seen: &seen, fm: fm)
        }
        return found.sorted(by: { displayOrder($0, $1) })
    }

    nonisolated private static func collect(
        from directory: URL,
        depth: Int,
        into found: inout [ScannedApp],
        seen: inout Set<String>,
        fm: FileManager
    ) {
        guard depth <= 3 else { return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .contentTypeKey]
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        for item in contents {
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isHidden == true { continue }
            if isApplication(item, values: values) {
                let scanned = ScannedApp(url: item)
                if scanned.name.isEmpty { continue }
                let keysToCheck = [scanned.id, item.standardizedFileURL.path]
                if keysToCheck.contains(where: { seen.contains($0) }) { continue }
                seen.insert(scanned.id)
                seen.insert(item.standardizedFileURL.path)
                found.append(scanned)
                continue
            }
            if values?.isPackage == true { continue }
            if values?.isDirectory == true {
                collect(from: item, depth: depth + 1, into: &found, seen: &seen, fm: fm)
            }
        }
    }

    nonisolated private static func isApplication(_ url: URL, values: URLResourceValues?) -> Bool {
        if url.pathExtension.lowercased() == "app" { return true }
        if let type = values?.contentType, type.conforms(to: .application) { return true }
        return values?.isPackage == true && url.pathExtension.lowercased() == "app"
    }

    // MARK: - Sort

    /// Pinyin / Latin initial for grouping. Han characters become pinyin first
    /// so 「微信」 lands under W; Latin names keep their first letter.
    nonisolated static func collation(for name: String) -> (section: String, key: String) {
        let text = NSMutableString(string: name)
        CFStringTransform(text, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(text, nil, kCFStringTransformToLatin, false)
        CFStringTransform(text, nil, kCFStringTransformStripDiacritics, false)
        let latin = (text as String)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let first = latin.unicodeScalars.first(where: { CharacterSet.alphanumerics.contains($0) })
        let section: String
        if let first {
            let letter = String(first).uppercased()
            section = ("A"..."Z").contains(letter) ? letter : "#"
        } else {
            section = "#"
        }
        return (section, latin.lowercased())
    }

    nonisolated private static func displayOrder(_ a: ScannedApp, _ b: ScannedApp) -> Bool {
        displayOrder(collation(for: a.name), name: a.name, collation(for: b.name), name: b.name)
    }

    nonisolated private static func displayOrder(_ a: AppItem, _ b: AppItem) -> Bool {
        displayOrder((a.section, a.sortKey), name: a.name, (b.section, b.sortKey), name: b.name)
    }

    nonisolated private static func displayOrder(
        _ a: (section: String, key: String), name aName: String,
        _ b: (section: String, key: String), name bName: String
    ) -> Bool {
        if a.section != b.section { return sectionOrder(a.section, b.section) }
        if a.key != b.key { return a.key < b.key }
        return aName.localizedStandardCompare(bName) == .orderedAscending
    }

    nonisolated private static func sectionOrder(_ a: String, _ b: String) -> Bool {
        if a == "#" { return false }
        if b == "#" { return true }
        return a < b
    }

    // MARK: - Resolve

    private func filter(_ items: [AppItem]) -> [AppItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    private func resolve(_ pin: Pinned) -> AppItem? {
        guard let url = locate(bundleIdentifier: pin.bundleIdentifier, paths: pin.path.map { [$0] } ?? []) else {
            return nil
        }
        if let existing = installed.first(where: { $0.id == pin.bundleIdentifier || $0.url.path == url.path || $0.id == pin.id }) {
            var item = existing
            item.pinned = true
            return item
        }
        return makeItem(from: ScannedApp(url: url), pinned: pinned)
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

    private func makeItem(from scanned: ScannedApp, pinned pins: [Pinned]) -> AppItem {
        makeItem(url: scanned.url, name: scanned.name, bundleIdentifier: scanned.bundleIdentifier, pins: pins)
    }

    private func makeItem(url: URL, name: String? = nil, bundleIdentifier: String?, pins: [Pinned]) -> AppItem {
        let identifier = bundleIdentifier ?? bundleID(of: url) ?? url.path
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 36, height: 36)
        let display = name ?? FileManager.default.displayName(atPath: url.path)
        let collation = Self.collation(for: display)
        let isPinned = pins.contains { $0.id == identifier || $0.path == url.path || $0.bundleIdentifier == identifier }
        let running: Bool = {
            if let bundle = bundleIdentifier ?? bundleID(of: url) {
                return !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
            }
            return false
        }()
        return AppItem(
            id: identifier,
            name: display,
            url: url,
            icon: icon,
            pinned: isPinned,
            running: running,
            section: collation.section,
            sortKey: collation.key
        )
    }

    private func applyPinnedFlags() {
        let pins = pinned
        for index in installed.indices {
            let item = installed[index]
            let identifier = item.id
            installed[index].pinned = pins.contains {
                $0.id == identifier || $0.path == item.url.path || $0.bundleIdentifier == identifier
            }
        }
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
            systemName: showing ? "square.grid.2x2.fill" : "square.grid.2x2",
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
        let groups = launcher.visibleGroups()
        let searching = !launcher.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("启动应用")
                    .font(GuardFont.sectionTitle)
                    .foregroundStyle(GuardInk.primary)
                if launcher.isScanning {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button {
                    launcher.pickApplication(holding: $picking)
                } label: {
                    Image(systemName: "plus")
                        .font(GuardFont.make(11, .semibold))
                }
                .buttonStyle(GuardCircleButtonStyle(size: 24))
                .guardQuickTooltip("添加不在常用目录里的应用")
                .accessibilityLabel("添加应用")
            }

            TextField("搜索", text: $launcher.query)
                .guardField()

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if pinned.isEmpty && groups.isEmpty {
                        Text(emptyMessage(searching: searching))
                            .font(GuardFont.body)
                            .foregroundStyle(GuardInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 8)
                    }

                    if !pinned.isEmpty {
                        sectionHeader("常用")
                        ForEach(pinned) { item in
                            row(item)
                        }
                    }
                    if !groups.isEmpty {
                        ForEach(groups) { group in
                            sectionHeader(group.letter)
                            ForEach(group.items) { item in
                                row(item)
                            }
                        }
                    } else if !pinned.isEmpty {
                        // Keep the tall body filled while the first scan runs,
                        // and when a search matches only 常用.
                        Text(emptyMessage(searching: searching))
                            .font(GuardFont.body)
                            .foregroundStyle(GuardInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(14)
        // A firm height is required: a macOS popover sizes to intrinsic
        // content, and a ScrollView's minimum is 0, so the popover otherwise
        // shrinks to 常用 and the full list gets no space.
        .frame(width: 320, height: Self.popoverHeight)
        .background(GuardInk.panelTop)
        .presentationBackground(GuardInk.panelTop)
        .onAppear {
            launcher.query = ""
            launcher.rescan()
        }
    }

    /// Large enough to show a useful run of apps, capped so it stays on screen
    /// below a top-trailing header button.
    private static var popoverHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return min(520, max(460, (screen * 0.55).rounded()))
    }

    private func emptyMessage(searching: Bool) -> String {
        if searching { return "没有匹配的应用。" }
        if launcher.isScanning && launcher.installed.isEmpty { return "正在扫描应用…" }
        return "没有找到应用。"
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(GuardFont.meta)
            .foregroundStyle(GuardInk.tertiary)
            .padding(.top, 2)
    }

    private func row(_ item: GuardLauncher.AppItem) -> some View {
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
            .guardQuickTooltip(item.pinned ? "取消置顶" : "置顶")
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
