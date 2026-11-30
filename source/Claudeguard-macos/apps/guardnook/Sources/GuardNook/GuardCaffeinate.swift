import AppKit
import Combine
import IOKit
import IOKit.pwr_mgt
import SwiftUI

/// Process-lifetime prevent-sleep control. A live `/usr/bin/caffeinate -dims -w <pid>`
/// child holds the assertion for as long as the toggle is on, including while the
/// panel is closed and the app is only in the menu bar. `-w` makes the child exit
/// if this process dies, so a crash does not leave an orphan keeping the Mac awake.
///
/// If `caffeinate` cannot be spawned, the same four assertion types are taken
/// in-process with `IOPMAssertionCreateWithName`. Those are also released when
/// this process exits.
///
/// On a Mac, confirm with:
///   `pgrep -lf '/usr/bin/caffeinate -dims'`
///   `pmset -g assertions`
/// While on, `pmset` should list PreventUserIdleDisplaySleep, PreventUserIdleSystemSleep,
/// PreventDiskIdle, and (on AC power) PreventSystemSleep, owned by `caffeinate` or
/// ClaudeGuard. They should disappear when the toggle is off.
@MainActor
final class GuardCaffeinate: ObservableObject {
    static let shared = GuardCaffeinate()
    static let defaultsKey = "guardnook.caffeinate.enabled"

    /// User intent, persisted across launches.
    @Published private(set) var isEnabled: Bool
    /// An assertion is actually held right now.
    @Published private(set) var isActive = false
    @Published private(set) var lastError: String?

    private var process: Process?
    private var assertions: [IOPMAssertionID] = []
    private var stopping = false
    private var restarts = 0
    private var quitObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.defaultsKey)
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { Self.shared.deactivate(clearingIntent: false) }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { Self.shared.recoverIfNeeded() }
        }
    }

    /// Re-acquire the assertion if the user left the toggle on. Call once at launch.
    func restore() {
        guard isEnabled else { return }
        activate()
    }

    func toggle() {
        // Drive the switch from reality so a failed restore retries on click
        // instead of merely clearing the saved preference.
        setEnabled(!isActive)
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.defaultsKey)
        if enabled {
            restarts = 0
            activate()
        } else {
            deactivate(clearingIntent: true)
        }
    }

    // MARK: - Hold / release

    private func activate() {
        stopping = false
        if isHeld { isActive = true; lastError = nil; return }
        lastError = nil
        if startCaffeinate() {
            isActive = true
            GuardLogModel.shared.transition(
                "caffeinate", value: "on", category: .application, level: .info,
                title: "已开启防止休眠",
                detail: "caffeinate -dims：阻止显示器、空闲、磁盘与系统（接电源时）休眠。关闭窗口不会取消。"
            )
            return
        }
        if startAssertions() {
            isActive = true
            GuardLogModel.shared.transition(
                "caffeinate", value: "on-assertion", category: .application, level: .info,
                title: "已开启防止休眠",
                detail: "已通过系统电源断言阻止休眠（caffeinate 未能启动，已改用同等断言）。"
            )
            return
        }
        isActive = false
        if lastError == nil { lastError = "无法创建防止休眠断言。" }
        GuardLogModel.shared.record(.application, .error, "防止休眠未能开启", detail: lastError ?? "")
    }

    private func deactivate(clearingIntent: Bool) {
        stopping = true
        stopCaffeinate()
        releaseAssertions()
        let wasActive = isActive
        isActive = false
        if clearingIntent { lastError = nil }
        if wasActive {
            GuardLogModel.shared.transition(
                "caffeinate", value: "off", category: .application, level: .info,
                title: "已关闭防止休眠",
                detail: "已结束 caffeinate 并释放电源断言。"
            )
        }
    }

    private var isHeld: Bool {
        if let process, process.isRunning { return true }
        return !assertions.isEmpty
    }

    private func recoverIfNeeded() {
        guard isEnabled, !stopping else { return }
        if isHeld {
            isActive = true
            return
        }
        isActive = false
        activate()
    }

    // MARK: - caffeinate child

    private func startCaffeinate() -> Bool {
        if let process, process.isRunning { return true }
        stopCaffeinate()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        child.arguments = ["-dims", "-w", String(ProcessInfo.processInfo.processIdentifier)]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                self?.handleCaffeinateExit(finished)
            }
        }
        do {
            try child.run()
            process = child
            return child.isRunning
        } catch {
            lastError = "无法启动 caffeinate：\(error.localizedDescription)"
            process = nil
            return false
        }
    }

    private func stopCaffeinate() {
        guard let child = process else { return }
        process = nil
        child.terminationHandler = nil
        if child.isRunning {
            child.terminate()
        }
    }

    private func handleCaffeinateExit(_ finished: Process) {
        guard process === finished else { return }
        process = nil
        guard isEnabled, !stopping else {
            isActive = isHeld
            return
        }
        restarts += 1
        if restarts <= 3, startCaffeinate() {
            isActive = true
            return
        }
        // caffeinate could not be kept alive; try an in-process assertion so the
        // toggle the user left on still actually prevents sleep.
        if startAssertions() {
            isActive = true
            lastError = nil
            return
        }
        isActive = false
        lastError = "caffeinate 已退出，防止休眠未在运行。"
        GuardLogModel.shared.record(.application, .error, "防止休眠已中断", detail: lastError ?? "")
    }

    // MARK: - IOPM fallback (same types as caffeinate -dims)

    /// `-d` display, `-i` idle system, `-m` disk, `-s` system (AC only).
    private static let assertionTypes = [
        "PreventUserIdleDisplaySleep",
        "PreventUserIdleSystemSleep",
        "PreventDiskIdle",
        "PreventSystemSleep",
    ]

    private func startAssertions() -> Bool {
        if !assertions.isEmpty { return true }
        var held: [IOPMAssertionID] = []
        var heldIdleSystem = false
        for type in Self.assertionTypes {
            var assertion = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(
                type as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "ClaudeGuard 防止休眠" as CFString,
                &assertion
            )
            if status == kIOReturnSuccess {
                held.append(assertion)
                if type == "PreventUserIdleSystemSleep" { heldIdleSystem = true }
            }
        }
        // PreventSystemSleep can be refused on battery; idle-system is the required floor.
        if heldIdleSystem {
            assertions = held
            return true
        }
        for assertion in held { IOPMAssertionRelease(assertion) }
        if lastError == nil { lastError = "系统拒绝了防止空闲休眠的断言。" }
        return false
    }

    private func releaseAssertions() {
        for assertion in assertions { IOPMAssertionRelease(assertion) }
        assertions.removeAll()
    }
}

struct GuardCaffeinateButton: View {
    @ObservedObject private var caffeinate = GuardCaffeinate.shared

    var body: some View {
        GuardHeaderIcon(
            systemName: caffeinate.isActive ? "cup.and.saucer.fill" : "cup.and.saucer",
            isActive: caffeinate.isActive || (caffeinate.isEnabled && !caffeinate.isActive),
            activeColor: caffeinate.isActive ? nil : GuardInk.warning,
            help: help,
            accessibilityLabel: "防止休眠"
        ) {
            caffeinate.toggle()
        }
        .accessibilityValue(Text(caffeinate.isActive ? "已开启" : "已关闭"))
    }

    private var help: String {
        if caffeinate.isActive {
            return "防止休眠已开启。关闭后恢复系统的正常休眠。"
        }
        if let error = caffeinate.lastError {
            return "防止休眠未能生效：\(error) 点击重试。"
        }
        return "防止休眠（显示器、空闲与系统，等同 caffeinate -dims）"
    }
}
