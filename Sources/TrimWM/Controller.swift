@preconcurrency import AppKit
import CoreGraphics
import Darwin
import Foundation
import OSLog
import ServiceManagement

enum LoginItemAction: Equatable { case none, register, unregister }

enum LoginItemPlanner {
    static func action(startAtLogin: Bool, status: SMAppService.Status) -> LoginItemAction {
        let registered = status == .enabled || status == .requiresApproval
        if startAtLogin { return registered ? .none : .register }
        return registered ? .unregister : .none
    }
}

enum CommandTargetResolver {
    static func resolve(
        liveFocused: WindowToken? = nil,
        frontmostPID: pid_t?,
        nativelyFocused: [WindowToken],
        world: World
    ) -> WindowToken? {
        if let liveFocused, world.workspace(of: liveFocused) != nil {
            return liveFocused
        }
        if let frontmostPID,
           let native = nativelyFocused.sorted().first(where: {
               $0.pid == frontmostPID && world.workspace(of: $0) != nil
           }) {
            return native
        }
        return world.visible.focused
    }
}

/// The window the focus border surrounds and its observed frame.
struct FocusBorderTarget: Equatable, Sendable {
    let window: CGWindowID
    let frame: CGRect
}

struct TabBarTab: Equatable, Sendable {
    let window: WindowToken
    let title: String
    let isActive: Bool
}

/// The tab bar of the visible workspace when it shows tabs.
struct TabBarModel: Equatable, Sendable {
    let frame: CGRect
    let settings: TabBarSettings
    let tabs: [TabBarTab]
    let border: BorderStyle
}

@MainActor
protocol WindowSystemControlling: AnyObject {
    var onUpdate: ((pid_t, [AXWindowSnapshot]) -> Void)? { get set }
    var onFrame: ((WindowToken, CGRect) -> Void)? { get set }
    var onApplicationActivated: ((pid_t) -> Void)? { get set }
    var onReorder: (() -> Void)? { get set }
    var onTitle: ((WindowToken, String) -> Void)? { get set }
    var mouseSurfaces: [MouseSurface] { get }
    func start()
    func stop()
    func rescan()
    func reveal(_ pid: pid_t)
    func frontmostFocusedWindow() -> WindowToken?
    func setFrame(
        _ frame: CGRect,
        for token: WindowToken,
        completion: @escaping @Sendable (AXFrameWriteResult) -> Void
    )
    func setFrameSync(_ frame: CGRect, for token: WindowToken) -> Bool
    func focus(_ token: WindowToken, raising: Bool)
    func releaseKeyboard() -> WindowToken?
    func returnKeyboard(to token: WindowToken)
    func close(_ token: WindowToken)
    func contains(_ token: WindowToken, bundleID: String) -> Bool
}

extension WindowSystem: WindowSystemControlling {}

protocol HotKeyControlling: AnyObject {
    var onCommand: (@Sendable (WMCommand) -> Void)? { get set }
    var unavailableChords: [String] { get }
    func register(_ bindings: [Binding]) throws
    func unregister()
    func retryUnavailable()
}

extension HotKeyManager: HotKeyControlling {}

protocol MouseControlling: AnyObject {
    var onWindow: (@Sendable (WindowToken) -> Void)? { get set }
    var onResize: (@Sendable (WindowToken, Direction, CGFloat) -> Void)? { get set }
    var onColumnMove: (@Sendable (WindowToken, WindowToken) -> Void)? { get set }
    var onColumnDragFeedback: (@Sendable (MouseColumnDragFeedback) -> Void)? { get set }
    func start(focusesOnMove: Bool) -> Bool
    func stop()
    func update(
        _ frames: [WindowToken: CGRect],
        frontToBack: [MouseSurface],
        columnDraggable: Set<WindowToken>
    )
    func targetAfterLayoutChange() -> WindowToken?
}

extension MouseFocusMonitor: MouseControlling {}

@MainActor
struct ControllerEnvironment {
    var isTrusted: () -> Bool
    var requestTrust: () -> Void
    var mainScreenBounds: () -> CGRect
    var displayBounds: () -> [CGRect]
    var frontmostPID: () -> pid_t?
    var runShell: (String) throws -> Void
    var openTextFile: (URL) throws -> Void
    var openAccessibilitySettings: () -> Void
    var terminate: () -> Void
    var watchConfig: (URL, @escaping @MainActor () -> Void) -> AnyObject? = { _, _ in nil }
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { _, work in work() }

    static var live: ControllerEnvironment {
        ControllerEnvironment(
            isTrusted: { WindowSystem.isTrusted },
            requestTrust: { WindowSystem.requestTrust() },
            mainScreenBounds: { WindowSystem.mainScreenBounds },
            displayBounds: { WindowSystem.displayBounds },
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            runShell: { command in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", command]
                try process.run()
            },
            openTextFile: { url in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-t", url.path]
                try process.run()
            },
            openAccessibilitySettings: {
                NSWorkspace.shared.open(
                    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
                )
            },
            terminate: { NSApplication.shared.terminate(nil) },
            watchConfig: { url, onChange in ConfigWatcher(url: url, onChange: onChange) },
            after: { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
            }
        )
    }
}

@MainActor
final class WMController {
    var onStatus: ((String, String?) -> Void)?
    var onWorkspaces: (([StatusWorkspace]) -> Void)?
    var onFocusBorder: ((FocusBorderTarget?) -> Void)?
    var onTabBar: ((TabBarModel?) -> Void)?
    var onColumnDragFeedback: ((Bool, CGRect?) -> Void)?
    var onBorderStyle: ((BorderStyle) -> Void)?
    var onSecureInputEnded: (() -> Void)?
    private(set) var isEnabled = false

    private let windowSystem: any WindowSystemControlling
    private let hotKeys: any HotKeyControlling
    private let mouse: any MouseControlling
    private let events = EventQueue()
    private let logger = Logger(subsystem: "de.cornz.TrimWM", category: "runtime")
    private let environment: ControllerEnvironment
    private var config: WMConfig
    private(set) var world = World()
    private var native: [WindowToken: AXWindowSnapshot] = [:]
    private var frameConstraints = FrameConstraintCache()
    private var appMinimumSizes: AppMinimumSizes
    private var ledger = FrameLedger()
    private var journal: CrashJournal
    private var mode = "default"
    private lazy var secureInputRelease = SecureInputRelease(environment: .init(
        release: { [weak self] in self?.windowSystem.releaseKeyboard() },
        restore: { [weak self] in self?.returnKeyboard(to: $0) },
        ended: { [weak self] in self?.onSecureInputEnded?() }
    ))
    private var systemStarted = false
    private var lastError: String?
    private var hotKeyWarning: String?
    private var hotKeyRetryScheduled = false
    private var published: (status: String, error: String?)?
    private var publishedWorkspaces: [StatusWorkspace]?
    private var publishedTabBar: TabBarModel?
    private var configWatcher: AnyObject?
    private var loadedConfigSource: String?

    private let configURL: URL

    convenience init() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        self.init(
            windowSystem: WindowSystem(),
            hotKeys: HotKeyManager(),
            mouse: MouseFocusMonitor(),
            environment: .live,
            configURL: FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".config/trimwm/config"),
            journal: CrashJournal(
                url: applicationSupport.appending(path: "TrimWM/crash-journal.json"),
                bootID: Self.bootID()
            ),
            appMinimumSizes: AppMinimumSizes(url: applicationSupport.appending(path: "TrimWM/minimum-sizes.json"))
        )
    }

    init(
        windowSystem: any WindowSystemControlling,
        hotKeys: any HotKeyControlling,
        mouse: any MouseControlling,
        environment: ControllerEnvironment,
        configURL: URL,
        journal: CrashJournal,
        appMinimumSizes: AppMinimumSizes = AppMinimumSizes(url: nil)
    ) {
        self.windowSystem = windowSystem
        self.hotKeys = hotKeys
        self.mouse = mouse
        self.environment = environment
        self.configURL = configURL
        config = (try? ConfigParser.parse(Self.defaultConfig)) ?? WMConfig()
        self.journal = journal
        self.appMinimumSizes = appMinimumSizes

        hotKeys.onCommand = { [weak self] command in
            self?.events.push(.command(command))
        }
        mouse.onWindow = { [weak self] window in
            self?.events.push(.mouse(window))
        }
        mouse.onResize = { [weak self] window, direction, pixels in
            self?.events.push(.mouseResize(window, direction, pixels))
        }
        mouse.onColumnMove = { [weak self] window, target in
            self?.events.push(.mouseColumnMove(window, target))
        }
        mouse.onColumnDragFeedback = { [weak self] feedback in
            self?.events.push(.mouseColumnDragFeedback(feedback))
        }
        windowSystem.onUpdate = { [weak self] pid, windows in self?.events.push(.windows(pid, windows)) }
        windowSystem.onFrame = { [weak self] window, frame in self?.events.push(.frameObserved(window, frame)) }
        windowSystem.onApplicationActivated = { [weak self] _ in self?.applyLayout() }
        windowSystem.onReorder = { [weak self] in self?.events.push(.windowsReordered) }
        windowSystem.onTitle = { [weak self] window, title in self?.events.push(.titleObserved(window, title)) }
        events.onDrain = { [weak self] pending in self?.handle(pending) }
    }

    func start() {
        configWatcher = environment.watchConfig(configURL) { [weak self] in self?.configFileChanged() }
        reload()
        if environment.isTrusted() { enable() }
        else {
            environment.requestTrust()
            publish(error: "Accessibility access is required; grant it, then choose Enable.")
        }
    }

    func enable() {
        guard !isEnabled else { return }
        guard environment.isTrusted() else {
            environment.requestTrust()
            publish(error: "Accessibility access is not granted yet.")
            return
        }
        do { try registerHotKeys(config.bindings["default"] ?? []) }
        catch { publish(error: "Hotkeys: \(error)"); return }
        mode = "default"
        world = World(workspaceCount: config.workspaceCount)
        world.setTabBar(config.tabs)
        native.removeAll()
        frameConstraints.reset()
        ledger.reset()
        isEnabled = true
        checkUnavailableHotKeys()
        if lastError?.hasPrefix("Accessibility") == true { lastError = nil }
        if !systemStarted { windowSystem.start(); systemStarted = true }
        else { windowSystem.rescan() }
        if !mouse.start(focusesOnMove: config.focusFollowsMouse) {
            lastError = "Could not create the mouse event tap."
        }
        publish()
    }

    func disable() {
        guard isEnabled || !journal.entries.isEmpty else { return }
        isEnabled = false
        secureInputRelease.stop()
        do { try registerPausedHotKeys(config) }
        catch {
            hotKeys.unregister()
            lastError = "Hotkeys: \(error)"
        }
        checkUnavailableHotKeys()
        mouse.stop()
        onFocusBorder?(nil)
        publishTabBar(bounds: environment.mainScreenBounds())
        onColumnDragFeedback?(false, nil)
        restoreJournal()
        publish()
    }

    func quit() {
        disable()
        hotKeys.unregister()
        windowSystem.stop()
        environment.terminate()
    }

    /// Reloads when a save changed the file's content.
    private func configFileChanged() {
        let source = try? String(contentsOf: configURL, encoding: .utf8)
        guard source != loadedConfigSource else { return }
        reload()
    }

    func reload() {
        do {
            let exists = FileManager.default.fileExists(atPath: configURL.path)
            let source = exists ? try String(contentsOf: configURL, encoding: .utf8) : Self.defaultConfig
            loadedConfigSource = exists ? source : nil
            let parsed = try ConfigParser.parse(source)
            try ConfigValidator.validate(parsed)
            if isEnabled, parsed.workspaceCount != config.workspaceCount {
                throw ConfigError.line(1, "workspace-count cannot change while enabled")
            }
            if isEnabled { try registerHotKeys(parsed.bindings["default"] ?? []) }
            else { try registerPausedHotKeys(parsed) }
            config = parsed
            world.setNiriSingleWindowFullWidth(config.niriSingleWindowFullWidth)
            world.setTabBar(config.tabs)
            onBorderStyle?(config.border)
            mode = "default"
            lastError = nil
            checkUnavailableHotKeys()
            if isEnabled, !mouse.start(focusesOnMove: config.focusFollowsMouse) {
                lastError = "Could not create the mouse event tap."
            }
            updateLoginItem()
            applyLayout()
        } catch {
            lastError = String(describing: error)
        }
        publish()
    }

    /// While disabled, only the default-mode `tiling` bindings stay
    /// registered, so a hotkey can enable TrimWM again.
    private func registerPausedHotKeys(_ config: WMConfig) throws {
        let bindings = (config.bindings["default"] ?? []).filter {
            if case .tiling = $0.command { true } else { false }
        }
        if bindings.isEmpty { hotKeys.unregister() }
        else { try hotKeys.register(bindings) }
    }

    private func registerHotKeys(_ bindings: [Binding]) throws {
        try hotKeys.register(bindings)
        secureInputRelease.bindings = bindings
    }

    /// Whether the focused window gave up the keyboard for a hotkey, which
    /// turns Secure Input off for that moment.
    var isReleasingSecureInput: Bool { secureInputRelease.isActive }

    func setSecureInput(_ active: Bool) {
        if active, isEnabled { secureInputRelease.start() } else { secureInputRelease.stop() }
    }

    /// A hotkey may have moved the focus although the app is still active.
    private func returnKeyboard(to window: WindowToken) {
        guard native[window] == nil || world.visible.focused == window else { return }
        windowSystem.returnKeyboard(to: window)
    }

    static let hotKeyRetryDelay: TimeInterval = 2

    /// Names the side-specific chords macOS left without an event tap and
    /// retries the tap until access is granted, without a relaunch.
    private func checkUnavailableHotKeys() {
        let chords = isEnabled ? hotKeys.unavailableChords : []
        hotKeyWarning = chords.isEmpty ? nil : "Unavailable without Input Monitoring: \(chords.joined(separator: ", "))"
        guard !chords.isEmpty, !hotKeyRetryScheduled else { return }
        hotKeyRetryScheduled = true
        environment.after(Self.hotKeyRetryDelay) { [weak self] in
            guard let self else { return }
            hotKeyRetryScheduled = false
            guard isEnabled else { return }
            hotKeys.retryUnavailable()
            checkUnavailableHotKeys()
            publish()
        }
    }

    func openAccessibilitySettings() {
        environment.openAccessibilitySettings()
    }

    func openConfig() {
        do {
            if !FileManager.default.fileExists(atPath: configURL.path) {
                try FileManager.default.createDirectory(
                    at: configURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Self.defaultConfig.write(to: configURL, atomically: true, encoding: .utf8)
            }
            try environment.openTextFile(configURL)
        } catch {
            publish(error: "Open configuration: \(error.localizedDescription)")
        }
    }

    func handle(_ pending: [WMEvent]) {
        for event in pending {
            switch event {
            case let .windows(pid, windows): accept(pid: pid, windows: windows)
            case let .frameObserved(window, frame): accept(frame: frame, for: window)
            case let .titleObserved(window, title): accept(title: title, for: window)
            case let .command(command): execute(command)
            case let .mouse(window): focusFromMouse(window)
            case let .mouseResize(window, direction, pixels): resizeFromMouse(window, direction: direction, pixels: pixels)
            case let .mouseColumnMove(window, target): moveColumnFromMouse(window, to: target)
            case let .mouseColumnDragFeedback(feedback): publishColumnDragFeedback(feedback)
            case .windowsReordered: republishFocusBorder()
            case let .frameWriteResult(window, frame, result):
                guard isEnabled else { continue }
                switch ledger.completed(frame, for: window, result: result) {
                case .none: break
                case let .write(next): write(next, to: window)
                case let .retry(next):
                    environment.after(FrameLedger.retryDelay) { [weak self] in
                        guard let self, isEnabled, ledger.isWritingFrame(for: window) else { return }
                        write(next, to: window)
                    }
                case let .refused(observed):
                    guard let observed else { break }
                    let learnedForApp = native[window].map {
                        appMinimumSizes.refused(target: frame, observed: observed, bundleID: $0.bundleID)
                    } ?? false
                    let learnedForWindow = FrameConstraintLearner.minimum(target: frame, observed: observed)
                        .map { frameConstraints.learn($0, for: window) } ?? false
                    if learnedForWindow || learnedForApp { applyLayout() }
                }
            }
        }
    }

    private func accept(frame: CGRect, for window: WindowToken) {
        guard isEnabled, let snapshot = native[window] else { return }
        snapshot.frame = frame
        acceptFloatingFrame(snapshot)
        ledger.observed(frame, for: window)
        forgetMinimums(below: snapshot)
        let bounds = environment.mainScreenBounds()
        let isManaged = world.workspace(of: window) != nil
        if Geometry.shouldReconcileRestoredWindow(
            isManaged: isManaged,
            hasJournalEntry: journal.entries[window] != nil,
            observed: frame,
            bounds: bounds
        ) {
            try? journal.remove(window)
            windowSystem.rescan()
            return
        }
        guard isManaged else { return }
        if journal.entries[window] != nil {
            let desired = world.visibleFrames(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            if Geometry.shouldClearJournal(observed: frame, desired: desired[window], bounds: bounds) {
                try? journal.remove(window)
            }
        }
        applyLayout()
    }

    private func accept(title: String, for window: WindowToken) {
        guard isEnabled, let snapshot = native[window] else { return }
        snapshot.title = title
        publishTabBar(bounds: environment.mainScreenBounds())
    }

    private func accept(pid: pid_t, windows: [AXWindowSnapshot]) {
        guard isEnabled else { return }
        let previous = native.keys.filter { $0.pid == pid }
        // A window hidden on another workspace keeps its place while its app
        // is hidden or orders it out. On the visible workspace it would only
        // leave an empty tile, unless its app is hidden and about to show it.
        let incoming = Set(windows.compactMap { window -> WindowToken? in
            if window.isOnScreen { return window.token }
            guard journal.entries[window.token] != nil else { return nil }
            let isVisible = world.workspace(of: window.token) == world.visibleWorkspace
            return !isVisible || window.isAppHidden ? window.token : nil
        })
        let focusedBeforeRemoval = world.visible.focused
        let removedFocusedWindow = focusedBeforeRemoval.map {
            previous.contains($0) && !incoming.contains($0)
        } ?? false
        for token in previous where !incoming.contains(token) {
            let reason = windows.contains { $0.token == token } ? "off screen" : windows.isEmpty ? "app lists no windows" : "not listed"
            logger.notice("window \(token.id) of \(self.native[token]?.bundleID ?? "?", privacy: .public) left workspace \(self.world.workspace(of: token) ?? 0): \(reason, privacy: .public)")
            native.removeValue(forKey: token)
            frameConstraints.remove(token)
            world.remove(token)
            ledger.remove(token)
        }

        let bounds = environment.mainScreenBounds()
        for window in windows where incoming.contains(window.token) {
            native[window.token] = window
            if world.workspace(of: window.token) == nil {
                if let entry = journal.entries[window.token], entry.bundleID == window.bundleID {
                    if window.isOnScreen, Geometry.isMeaningfullyVisible(window.frame, in: bounds) {
                        try? journal.remove(window.token)
                    }
                    else {
                        if ledger.needsWrite(entry.frame, for: window.token) { write(entry.frame, to: window.token) }
                        continue
                    }
                }
                guard window.isOnCurrentSpace, window.isOnScreen, window.frame.intersects(bounds) else { continue }
                let rule = config.rules.first { $0.bundleID.caseInsensitiveCompare(window.bundleID) == .orderedSame }
                let workspace = min(config.workspaceCount, max(1, rule?.workspace ?? world.visibleWorkspace))
                let floating = window.disposition == .floating || rule?.floating == true
                world.add(window.token, to: workspace, floating: floating ? window.frame : nil,
                          bounds: bounds, gaps: config.gaps,
                          minimumSizes: minimumSizes)
            }
            acceptFloatingFrame(window)
            ledger.observed(window.frame, for: window.token)
            forgetMinimums(below: window)
        }
        if environment.frontmostPID() == pid,
           let focused = windows.first(where: { incoming.contains($0.token) && $0.isFocused }),
           world.workspace(of: focused.token) != nil {
            world.focus(
                focused.token,
                bounds: bounds,
                gaps: config.gaps,
                minimumSizes: minimumSizes
            )
        }
        let desired = world.visibleFrames(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
        for window in windows where incoming.contains(window.token) && journal.entries[window.token] != nil {
            if Geometry.shouldClearJournal(observed: window.frame, desired: desired[window.token], bounds: bounds) {
                try? journal.remove(window.token)
            }
        }
        applyLayout()
        if removedFocusedWindow, let replacement = world.visible.focused { focusNatively(replacement) }
    }

    /// Focusing a tile must not raise it over the floating windows above it:
    /// macOS then lets nothing bring another app's window back on top.
    private func focusNatively(_ window: WindowToken) {
        let visible = world.visible
        let covering = visible.floating.filter { $0.key != window && native[$0.key]?.isOnScreen == true }
        guard visible.fullscreen == nil, visible.floating[window] == nil, !covering.isEmpty,
              let frame = world.visibleFrames(
                bounds: environment.mainScreenBounds(),
                gaps: config.gaps,
                minimumSizes: minimumSizes
              )[window]
        else { return windowSystem.focus(window, raising: true) }
        windowSystem.focus(window, raising: !covering.values.contains { $0.intersects(frame) })
    }

    private func acceptFloatingFrame(_ window: AXWindowSnapshot) {
        // Ignore our own hide/restore, fullscreen, and resize echoes. Only
        // freely positioned visible windows may replace their stored frame.
        guard window.isOnCurrentSpace,
              journal.entries[window.token] == nil,
              !ledger.isWritingFrame(for: window.token),
              Geometry.isMeaningfullyVisible(window.frame, in: environment.mainScreenBounds())
        else { return }
        world.updateVisibleFloatingFrame(window.frame, for: window.token)
    }

    private func applyLayout() {
        guard isEnabled else { return }
        let bounds = environment.mainScreenBounds()
        let minimumSizes = self.minimumSizes
        world.reflowVisibleToFit(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
        let desired = world.visibleFrames(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
        var visibleForMouse: [WindowToken: CGRect] = [:]
        var toJournal: [JournalEntry] = []
        var visibleWrites: [(WindowToken, CGRect)] = []
        var hiddenWrites: [(WindowToken, CGRect)] = []

        for (token, window) in native where world.workspace(of: token) != nil {
            guard window.isOnCurrentSpace, window.isOnScreen || journal.entries[token] != nil else { continue }
            if let frame = desired[token], frame.intersects(bounds) {
                visibleForMouse[token] = frame
                visibleWrites.append((token, frame))
            } else {
                if journal.entries[token] == nil, Geometry.isMeaningfullyVisible(window.frame, in: bounds) {
                    toJournal.append(JournalEntry(bootID: journal.bootID, token: token, bundleID: window.bundleID, frame: window.frame))
                }
                let hidden = Geometry.sideHiddenFrame(
                    window.frame,
                    mainBounds: bounds,
                    displayBounds: environment.displayBounds()
                )
                hiddenWrites.append((token, hidden))
            }
        }
        if !toJournal.isEmpty {
            do { try journal.record(toJournal) }
            catch {
                lastError = "Crash journal failed; hiding was cancelled: \(error)"
                mouse.update(
                    visibleForMouse,
                    frontToBack: windowSystem.mouseSurfaces,
                    columnDraggable: columnDraggableWindows
                )
                publishFocusBorder(desired, bounds: bounds)
                publishTabBar(bounds: bounds)
                publish()
                return
            }
        }
        for (token, frame) in visibleWrites + hiddenWrites where ledger.needsWrite(frame, for: token) {
            write(frame, to: token)
        }
        mouse.update(
            visibleForMouse,
            frontToBack: windowSystem.mouseSurfaces,
            columnDraggable: columnDraggableWindows
        )
        publishFocusBorder(desired, bounds: bounds)
        publishTabBar(bounds: bounds)
        publish()
    }

    private func publishTabBar(bounds: CGRect) {
        var model: TabBarModel?
        if isEnabled,
           world.visible.fullscreen == nil,
           case let .tabs(layout) = world.visible.layout,
           layout.focused.flatMap({ native[$0]?.isOnCurrentSpace }) == true,
           let frame = layout.barFrame(in: bounds, gaps: config.gaps, floating: world.visible.floating.count) {
            // Floating windows follow the tabs, in the order `focus next` visits them.
            model = TabBarModel(
                frame: frame,
                settings: layout.bar,
                tabs: world.visible.windows.map {
                    TabBarTab(window: $0, title: native[$0]?.title ?? "", isActive: $0 == world.visible.focused)
                },
                border: config.border
            )
        }
        guard model != publishedTabBar else { return }
        publishedTabBar = model
        onTabBar?(model)
    }

    /// Shows the tab picked in the tab bar.
    func selectTab(_ window: WindowToken) {
        focusFromMouse(window)
    }

    /// A tab closed with the middle mouse button, as in a browser, closes its
    /// window. The window leaves the layout when the app reports it gone.
    func closeTab(_ window: WindowToken) {
        guard isEnabled, world.workspace(of: window) != nil else { return }
        windowSystem.close(window)
    }

    /// The border is ordered directly above its target once; after windows
    /// are reordered it is placed above its target again.
    private func republishFocusBorder() {
        guard isEnabled else { return }
        let bounds = environment.mainScreenBounds()
        publishFocusBorder(
            world.visibleFrames(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes),
            bounds: bounds
        )
    }

    private func publishFocusBorder(_ desired: [WindowToken: CGRect], bounds: CGRect) {
        // The border follows the window's observed frame, not the layout's:
        // a window that snaps to a grid, refuses a size, or is still on its
        // way would otherwise sit inside or outside its border.
        guard let window = world.visible.focused,
              world.visible.showsFocusBorder(singleWindow: config.border.singleWindow),
              window.pid == environment.frontmostPID(),
              let snapshot = native[window],
              snapshot.isOnCurrentSpace,
              desired[window]?.intersects(bounds) == true,
              snapshot.frame.intersects(bounds)
        else {
            onFocusBorder?(nil)
            return
        }
        onFocusBorder?(FocusBorderTarget(window: window.id, frame: snapshot.frame))
    }

    func execute(_ command: WMCommand) {
        if command == .reload { reload(); return }
        if case let .tiling(value) = command {
            switch value {
            case .toggle: if isEnabled { disable() } else { enable() }
            case .enable: enable()
            case .disable: disable()
            }
            return
        }
        guard isEnabled else { return }
        let bounds = environment.mainScreenBounds()
        switch command {
        case let .focus(direction):
            world.focus(direction, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            focusCurrent()
        case .focusNext:
            world.focusNext(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            focusCurrent()
        case let .move(direction):
            world.moveFocused(direction, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            applyLayout()
        case let .resize(direction, pixels): world.resizeFocused(direction, pixels: pixels, bounds: bounds); applyLayout()
        case let .workspace(index):
            world.switchWorkspace(to: index)
            applyLayout()
            revealVisibleWorkspace()
            if let window = mouse.targetAfterLayoutChange(), world.workspace(of: window) == index {
                focusFromMouse(window)
            } else if let window = world.visible.focused {
                focusNatively(window)
            }
        case let .moveToWorkspace(index, follow):
            let window = liveCommandWindow()
            if let window, let frame = native[window]?.frame {
                world.move(
                    window,
                    to: index,
                    follow: follow,
                    currentFrame: frame,
                    bounds: bounds,
                    gaps: config.gaps,
                    minimumSizes: minimumSizes
                )
                applyLayout()
                if follow { revealVisibleWorkspace() }
            }
        case let .layout(mode):
            world.changeVisibleLayout(
                to: mode,
                bounds: bounds,
                gaps: config.gaps,
                minimumSizes: minimumSizes
            )
            world.setNiriSingleWindowFullWidth(config.niriSingleWindowFullWidth)
            applyLayout()
        case .balance: world.balanceVisible(); applyLayout()
        case let .consume(direction):
            synchronizeVisibleCommandFocus()
            world.consume(direction, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            applyLayout()
        case let .expel(direction):
            synchronizeVisibleCommandFocus()
            world.expel(direction, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            applyLayout()
        case .centerColumn:
            world.centerColumn(bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            applyLayout()
        case let .setColumnWidth(width):
            world.setColumnWidth(width, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
            applyLayout()
        case let .floating(value):
            if let window = world.visible.focused, let frame = native[window]?.frame {
                let currentlyFloating = world.visible.floating[window] != nil
                if value == .toggle || (value == .enable && !currentlyFloating) || (value == .disable && currentlyFloating) {
                    world.toggleFloating(
                        window,
                        frame: frame,
                        bounds: bounds,
                        gaps: config.gaps,
                        minimumSizes: minimumSizes
                    )
                    applyLayout()
                }
            }
        case .fullscreen:
            if let window = liveCommandWindow(),
               world.workspace(of: window) == world.visibleWorkspace {
                world.focusIfVisible(
                    window,
                    bounds: bounds,
                    gaps: config.gaps,
                    minimumSizes: minimumSizes
                )
                world.setFullscreen(window, enabled: world.visible.fullscreen != window)
                applyLayout()
            }
        case let .mode(name):
            guard let bindings = config.bindings[name] else { return }
            do { try registerHotKeys(bindings); mode = name; lastError = nil; checkUnavailableHotKeys() }
            catch { lastError = String(describing: error) }
            publish()
        case let .execute(shellCommand):
            do { try environment.runShell(shellCommand) }
            catch { lastError = String(describing: error); publish() }
        case .reload, .tiling, .nop: break
        }
    }

    /// Windows of the visible workspace that went off screen while it was
    /// hidden: their app was hidden, or it ordered them out. Unhide the app,
    /// or rescan it so they stop holding an empty tile.
    private func revealVisibleWorkspace() {
        let pids = Set(world.visible.windows.compactMap { native[$0] }.filter { !$0.isOnScreen }.map(\.token.pid))
        for pid in pids.sorted() { windowSystem.reveal(pid) }
    }

    private func focusCurrent() {
        if let window = world.visible.focused { focusNatively(window) }
        applyLayout()
    }

    private func liveCommandWindow() -> WindowToken? {
        CommandTargetResolver.resolve(
            liveFocused: windowSystem.frontmostFocusedWindow(),
            frontmostPID: environment.frontmostPID(),
            nativelyFocused: native.values.filter(\.isFocused).map(\.token),
            world: world
        )
    }

    private func synchronizeVisibleCommandFocus() {
        guard let window = liveCommandWindow(), world.workspace(of: window) == world.visibleWorkspace else { return }
        world.focusIfVisible(
            window,
            bounds: environment.mainScreenBounds(),
            gaps: config.gaps,
            minimumSizes: minimumSizes
        )
    }

    private func write(_ frame: CGRect, to window: WindowToken) {
        windowSystem.setFrame(frame, for: window) { [weak self] result in
            self?.events.push(.frameWriteResult(window, frame, result))
        }
    }

    /// A window seen below a learned minimum proves it wrong. Only tiled
    /// windows speak for their app: its dialogs and panels may be smaller.
    private func forgetMinimums(below window: AXWindowSnapshot) {
        frameConstraints.observed(window.frame.size, for: window.token)
        if window.disposition == .tiled {
            appMinimumSizes.observed(window.frame.size, bundleID: window.bundleID)
        }
    }

    private var minimumSizes: [WindowToken: CGSize] {
        native.mapValues { snapshot in
            let learned = frameConstraints.value(for: snapshot.token) ?? CGSize(width: 1, height: 1)
            let app = appMinimumSizes.value(for: snapshot.bundleID) ?? CGSize(width: 1, height: 1)
            return CGSize(
                width: max(1, snapshot.minimumSize.width, learned.width, app.width),
                height: max(1, snapshot.minimumSize.height, learned.height, app.height)
            )
        }
    }

    private func focusFromMouse(_ window: WindowToken) {
        guard isEnabled, world.workspace(of: window) == world.visibleWorkspace else { return }
        world.focusIfVisible(
            window,
            bounds: environment.mainScreenBounds(),
            gaps: config.gaps,
            minimumSizes: minimumSizes
        )
        focusNatively(window)
        applyLayout()
    }

    private func resizeFromMouse(_ window: WindowToken, direction: Direction, pixels: CGFloat) {
        guard isEnabled, world.workspace(of: window) == world.visibleWorkspace else { return }
        let bounds = environment.mainScreenBounds()
        world.focusIfVisible(window, bounds: bounds, gaps: config.gaps, minimumSizes: minimumSizes)
        world.resizeFocused(direction, pixels: pixels, bounds: bounds)
        applyLayout()
    }

    private func moveColumnFromMouse(_ window: WindowToken, to target: WindowToken) {
        guard isEnabled,
              world.workspace(of: window) == world.visibleWorkspace,
              world.workspace(of: target) == world.visibleWorkspace
        else { return }
        world.moveTiledItem(
            containing: window,
            to: target,
            bounds: environment.mainScreenBounds(),
            gaps: config.gaps,
            minimumSizes: minimumSizes
        )
        applyLayout()
    }

    private func publishColumnDragFeedback(_ feedback: MouseColumnDragFeedback) {
        guard isEnabled else {
            onColumnDragFeedback?(false, nil)
            return
        }
        switch feedback {
        case .inactive:
            onColumnDragFeedback?(false, nil)
        case let .active(target):
            onColumnDragFeedback?(true, target.flatMap(columnDragTargetFrame))
        }
    }

    private func columnDragTargetFrame(_ target: WindowToken) -> CGRect? {
        let frames = world.visibleFrames(
            bounds: environment.mainScreenBounds(),
            gaps: config.gaps,
            minimumSizes: minimumSizes
        )
        switch world.visible.layout {
        case .autotile:
            return frames[target]
        case .tabs:
            return nil
        case let .niri(layout):
            guard let column = layout.columns.first(where: { $0.windows.contains(target) }) else { return nil }
            let columnFrames = column.windows.compactMap { frames[$0] }
            guard let first = columnFrames.first else { return nil }
            return columnFrames.dropFirst().reduce(first) { $0.union($1) }
        }
    }

    private var columnDraggableWindows: Set<WindowToken> {
        world.visible.fullscreen == nil && world.visible.layout.mode != .tabs ? Set(world.visible.layout.windows) : []
    }

    private func restoreJournal() {
        for (token, entry) in journal.entries.sorted(by: { $0.key < $1.key }) {
            if windowSystem.contains(token, bundleID: entry.bundleID), windowSystem.setFrameSync(entry.frame, for: token) {
                try? journal.remove(token)
            }
        }
        ledger.reset()
    }

    private func updateLoginItem() {
        guard Bundle.main.bundleURL.path.hasPrefix("/Applications/") else { return }
        do {
            switch LoginItemPlanner.action(startAtLogin: config.startAtLogin, status: SMAppService.mainApp.status) {
            case .none: break
            case .register: try SMAppService.mainApp.register()
            case .unregister: try SMAppService.mainApp.unregister()
            }
        } catch { lastError = "Login item: \(error.localizedDescription)" }
    }

    private func publish(error: String? = nil) {
        if let error { lastError = error }
        let workspaces = isEnabled ? world.statusWorkspaces : []
        if workspaces != publishedWorkspaces {
            publishedWorkspaces = workspaces
            onWorkspaces?(workspaces)
        }
        let next = (isEnabled ? world.statusText : "Paused", lastError ?? hotKeyWarning)
        guard published?.status != next.0 || published?.error != next.1 else { return }
        published = next
        if let error = next.1 { logger.error("\(next.0, privacy: .public): \(error, privacy: .public)") }
        else { logger.notice("\(next.0, privacy: .public)") }
        onStatus?(next.0, next.1)
    }

    private static func bootID() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
        return String(decoding: bytes[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static let defaultConfig = """
    set $mod alt
    workspace-count 10
    gaps inner 0
    gaps outer 0
    niri single-window-full-width true
    tabs position top
    tabs autohide false
    focus-follows-mouse true
    start-at-login true
    border color accent
    border width 2
    border radius auto
    border single-window true
    bindsym $mod+j focus left
    bindsym $mod+k focus down
    bindsym $mod+l focus up
    bindsym $mod+; focus right
    bindsym $mod+q focus next
    bindsym $mod+Shift+j move left
    bindsym $mod+Shift+k move down
    bindsym $mod+Shift+l move up
    bindsym $mod+Shift+; move right
    bindsym $mod+f fullscreen
    bindsym $mod+w layout niri
    bindsym $mod+Shift+e layout autotile
    bindsym $mod+t layout tabs
    bindsym $mod+Shift+space floating toggle
    bindsym $mod+comma consume left
    bindsym $mod+period consume right
    bindsym $mod+Shift+comma expel left
    bindsym $mod+Shift+period expel right
    bindsym $mod+c center-column
    bindsym $mod+1 workspace 1
    bindsym $mod+2 workspace 2
    bindsym $mod+3 workspace 3
    bindsym $mod+4 workspace 4
    bindsym $mod+5 workspace 5
    bindsym $mod+6 workspace 6
    bindsym $mod+7 workspace 7
    bindsym $mod+8 workspace 8
    bindsym $mod+9 workspace 9
    bindsym $mod+0 workspace 10
    bindsym $mod+Shift+1 move-to-workspace 1 follow
    bindsym $mod+Shift+2 move-to-workspace 2 follow
    bindsym $mod+Shift+3 move-to-workspace 3 follow
    bindsym $mod+Shift+4 move-to-workspace 4 follow
    bindsym $mod+Shift+5 move-to-workspace 5 follow
    bindsym $mod+Shift+6 move-to-workspace 6 follow
    bindsym $mod+Shift+7 move-to-workspace 7 follow
    bindsym $mod+Shift+8 move-to-workspace 8 follow
    bindsym $mod+Control+1 move-to-workspace 1
    bindsym $mod+Control+2 move-to-workspace 2
    bindsym $mod+Control+3 move-to-workspace 3
    bindsym $mod+Control+4 move-to-workspace 4
    bindsym $mod+Control+5 move-to-workspace 5
    bindsym $mod+Control+6 move-to-workspace 6
    bindsym $mod+Control+7 move-to-workspace 7
    bindsym $mod+Control+8 move-to-workspace 8
    bindsym $mod+Shift+0 balance-sizes
    bindsym $mod+return exec open -a Warp
    bindsym $mod+Shift+c reload
    bindsym $mod+Shift+p tiling toggle
    bindsym $mod+r mode resize
    mode resize {
        bindsym h resize left -50
        bindsym j resize down 50
        bindsym k resize up -50
        bindsym l resize right 50
        bindsym return mode default
        bindsym escape mode default
        bindsym r mode default
    }
    assign [app_id="com.apple.MobileSMS"] workspace 5
    assign [app_id="com.tinyspeck.slackmacgap"] workspace 5
    assign [app_id="com.hnc.Discord"] workspace 5
    assign [app_id="com.apple.Safari"] workspace 1
    assign [app_id="com.microsoft.edgemac"] workspace 1
    assign [app_id="com.todesktop.230313mzl4w4u92"] workspace 2
    assign [app_id="com.jetbrains.WebStorm"] workspace 2
    assign [app_id="com.openai.Codex"] workspace 6
    for_window [app_id="com.jetbrains.IntelliJ"] floating enable
    for_window [app_id="com.1password.1password"] floating enable
    for_window [app_id="com.apple.systempreferences"] floating enable
    for_window [app_id="com.apple.finder"] floating enable
    for_window [app_id="com.apple.QuickTimePlayerX"] floating enable
    """
}
