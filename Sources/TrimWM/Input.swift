@preconcurrency import Carbon
import CoreGraphics
import Foundation

enum HotKeyError: Error, Equatable {
    case invalidChord(String), unsupportedKey(String), carbon(OSStatus)
}

enum ModifierFamily: Hashable, Sendable { case option, shift, control, command }

enum SidedModifier: Hashable, Sendable {
    case leftOption, rightOption, leftShift, rightShift
    case leftControl, rightControl, leftCommand, rightCommand

    var family: ModifierFamily {
        switch self {
        case .leftOption, .rightOption: .option
        case .leftShift, .rightShift: .shift
        case .leftControl, .rightControl: .control
        case .leftCommand, .rightCommand: .command
        }
    }

    var opposite: SidedModifier {
        switch self {
        case .leftOption: .rightOption
        case .rightOption: .leftOption
        case .leftShift: .rightShift
        case .rightShift: .leftShift
        case .leftControl: .rightControl
        case .rightControl: .leftControl
        case .leftCommand: .rightCommand
        case .rightCommand: .leftCommand
        }
    }
}

struct HotKeyPlan: Equatable, Sendable {
    let chord: String
    let keyCode: UInt32
    let modifiers: UInt32
    let sidedModifiers: Set<SidedModifier>
    let command: WMCommand

    func conflicts(with other: HotKeyPlan) -> Bool {
        guard keyCode == other.keyCode, modifiers == other.modifiers else { return false }
        for family in [ModifierFamily.option, .shift, .control, .command] {
            let ownSide = sidedModifiers.first { $0.family == family }
            let otherSide = other.sidedModifiers.first { $0.family == family }
            if let ownSide, let otherSide, ownSide != otherSide { return false }
        }
        return true
    }
}

enum HotKeyPlanner {
    static func plan(_ binding: Binding) throws -> HotKeyPlan {
        let parts = binding.chord.split(separator: "+").map { $0.lowercased() }
        guard let key = parts.last, !key.isEmpty else { throw HotKeyError.invalidChord(binding.chord) }
        var modifiers: UInt32 = 0
        var modifierFamilies: Set<ModifierFamily> = []
        var sidedModifiers: Set<SidedModifier> = []
        for modifier in parts.dropLast() {
            let parsed: (family: ModifierFamily, carbon: UInt32, side: SidedModifier?)
            switch modifier {
            case "alt", "option": parsed = (.option, UInt32(optionKey), nil)
            case "left-alt", "left-option": parsed = (.option, UInt32(optionKey), .leftOption)
            case "right-alt", "right-option": parsed = (.option, UInt32(optionKey), .rightOption)
            case "shift": parsed = (.shift, UInt32(shiftKey), nil)
            case "left-shift": parsed = (.shift, UInt32(shiftKey), .leftShift)
            case "right-shift": parsed = (.shift, UInt32(shiftKey), .rightShift)
            case "ctrl", "control": parsed = (.control, UInt32(controlKey), nil)
            case "left-ctrl", "left-control": parsed = (.control, UInt32(controlKey), .leftControl)
            case "right-ctrl", "right-control": parsed = (.control, UInt32(controlKey), .rightControl)
            case "cmd", "command": parsed = (.command, UInt32(cmdKey), nil)
            case "left-cmd", "left-command": parsed = (.command, UInt32(cmdKey), .leftCommand)
            case "right-cmd", "right-command": parsed = (.command, UInt32(cmdKey), .rightCommand)
            default: throw HotKeyError.invalidChord(binding.chord)
            }
            guard modifierFamilies.insert(parsed.family).inserted else {
                throw HotKeyError.invalidChord(binding.chord)
            }
            modifiers |= parsed.carbon
            if let side = parsed.side { sidedModifiers.insert(side) }
        }
        guard let code = keyCodes[String(key)] else { throw HotKeyError.unsupportedKey(String(key)) }
        return HotKeyPlan(
            chord: binding.chord,
            keyCode: code,
            modifiers: modifiers,
            sidedModifiers: sidedModifiers,
            command: binding.command
        )
    }

    private static let keyCodes: [String: UInt32] = [
        "a": UInt32(kVK_ANSI_A), "b": UInt32(kVK_ANSI_B), "c": UInt32(kVK_ANSI_C), "d": UInt32(kVK_ANSI_D),
        "e": UInt32(kVK_ANSI_E), "f": UInt32(kVK_ANSI_F), "g": UInt32(kVK_ANSI_G), "h": UInt32(kVK_ANSI_H),
        "i": UInt32(kVK_ANSI_I), "j": UInt32(kVK_ANSI_J), "k": UInt32(kVK_ANSI_K), "l": UInt32(kVK_ANSI_L),
        "m": UInt32(kVK_ANSI_M), "n": UInt32(kVK_ANSI_N), "o": UInt32(kVK_ANSI_O), "p": UInt32(kVK_ANSI_P),
        "q": UInt32(kVK_ANSI_Q), "r": UInt32(kVK_ANSI_R), "s": UInt32(kVK_ANSI_S), "t": UInt32(kVK_ANSI_T),
        "u": UInt32(kVK_ANSI_U), "v": UInt32(kVK_ANSI_V), "w": UInt32(kVK_ANSI_W), "x": UInt32(kVK_ANSI_X),
        "y": UInt32(kVK_ANSI_Y), "z": UInt32(kVK_ANSI_Z),
        "0": UInt32(kVK_ANSI_0), "1": UInt32(kVK_ANSI_1), "2": UInt32(kVK_ANSI_2), "3": UInt32(kVK_ANSI_3),
        "4": UInt32(kVK_ANSI_4), "5": UInt32(kVK_ANSI_5), "6": UInt32(kVK_ANSI_6), "7": UInt32(kVK_ANSI_7),
        "8": UInt32(kVK_ANSI_8), "9": UInt32(kVK_ANSI_9), ";": UInt32(kVK_ANSI_Semicolon),
        "comma": UInt32(kVK_ANSI_Comma), "period": UInt32(kVK_ANSI_Period),
        "return": UInt32(kVK_Return), "enter": UInt32(kVK_Return), "escape": UInt32(kVK_Escape), "space": UInt32(kVK_Space),
    ]
}

struct ModifierKeyState: Equatable, Sendable {
    var pressed: Set<SidedModifier> = []

    func contains(_ modifier: SidedModifier) -> Bool { pressed.contains(modifier) }

    init(pressed: Set<SidedModifier> = []) {
        self.pressed = pressed
    }

    init(flags: CGEventFlags) {
        let raw = UInt32(truncatingIfNeeded: flags.rawValue)
        let pairs: [(SidedModifier, UInt32)] = [
            (.leftOption, UInt32(NX_DEVICELALTKEYMASK)),
            (.rightOption, UInt32(NX_DEVICERALTKEYMASK)),
            (.leftShift, UInt32(NX_DEVICELSHIFTKEYMASK)),
            (.rightShift, UInt32(NX_DEVICERSHIFTKEYMASK)),
            (.leftControl, UInt32(NX_DEVICELCTLKEYMASK)),
            (.rightControl, UInt32(NX_DEVICERCTLKEYMASK)),
            (.leftCommand, UInt32(NX_DEVICELCMDKEYMASK)),
            (.rightCommand, UInt32(NX_DEVICERCMDKEYMASK)),
        ]
        pressed = Set(pairs.compactMap { modifier, mask in
            raw & mask != 0 ? modifier : nil
        })
    }
}

extension ModifierKeyState {
    /// The modifiers held now, which stay readable under Secure Input. The
    /// flags may lack the side; the key states then tell it.
    @MainActor static var current: ModifierKeyState {
        let flags = CGEventSource.flagsState(.hidSystemState)
        var state = ModifierKeyState(flags: flags)
        let keys: [(CGEventFlags, SidedModifier, Int, SidedModifier, Int)] = [
            (.maskAlternate, .leftOption, kVK_Option, .rightOption, kVK_RightOption),
            (.maskControl, .leftControl, kVK_Control, .rightControl, kVK_RightControl),
            (.maskCommand, .leftCommand, kVK_Command, .rightCommand, kVK_RightCommand),
        ]
        for (mask, left, leftKey, right, rightKey) in keys
        where flags.contains(mask) && !state.contains(left) && !state.contains(right) {
            let isRight = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(rightKey))
            let isLeft = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(leftKey))
            if isRight { state.pressed.insert(right) }
            if isLeft || !isRight { state.pressed.insert(left) }
        }
        return state
    }
}

enum SidedHotKeyMatcher {
    static func match(
        keyCode: UInt32,
        modifiers: UInt32,
        state: ModifierKeyState,
        plans: [HotKeyPlan]
    ) -> HotKeyPlan? {
        plans.first { plan in
            guard plan.keyCode == keyCode, plan.modifiers == modifiers else { return false }
            return plan.sidedModifiers.allSatisfy {
                state.contains($0) && !state.contains($0.opposite)
            }
        }
    }

    static func carbonModifiers(from flags: CGEventFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
        if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
        return modifiers
    }
}

/// Secure Event Input, which password fields turn on, withholds keystrokes
/// from event taps and from hotkeys such as Option chords that could capture
/// password characters. A browser can keep it on after its field lost focus.
enum SecureInputState: Equatable, Sendable {
    case off
    case on(pid: pid_t?)

    static var current: SecureInputState {
        guard IsSecureEventInputEnabled() else { return .off }
        return .on(pid: ownerPID(session: CGSessionCopyCurrentDictionary() as? [String: Any]))
    }

    static func ownerPID(session: [String: Any]?) -> pid_t? {
        (session?["kCGSSessionSecureInputPID"] as? NSNumber).map(\.int32Value).flatMap { $0 > 0 ? $0 : nil }
    }
}

/// Lets hotkeys work while a password field is focused. macOS withholds Option
/// chords and everything an event tap sees while Secure Input is on, so while
/// such a modifier is held, the focused window gives up the keyboard. Its app
/// then turns Secure Input off itself. Only modifier keys are looked at.
@MainActor
final class SecureInputRelease {
    struct Environment {
        var isSecure: @MainActor () -> Bool = { IsSecureEventInputEnabled() }
        var held: @MainActor () -> ModifierKeyState = { .current }
        /// Takes the keyboard from the focused window and names that window.
        var release: @MainActor () -> WindowToken?
        /// Returns the keyboard unless a hotkey moved the focus elsewhere.
        var restore: @MainActor (WindowToken) -> Void
        /// Secure Input is off for another reason than the release.
        var ended: @MainActor () -> Void
    }

    static let interval: TimeInterval = 0.008
    /// How long an app may take to turn Secure Input on again.
    static let settleDelay: TimeInterval = 0.3

    var bindings: [Binding] = [] {
        didSet { plans = bindings.compactMap { try? HotKeyPlanner.plan($0) }.filter(Self.isWithheld) }
    }
    /// Whether Secure Input is off only because of this.
    var isActive: Bool { released != nil || ProcessInfo.processInfo.systemUptime < settledAt }

    private let environment: Environment
    private var plans: [HotKeyPlan] = []
    private var released: WindowToken?
    private var turnedOff = false
    private var settledAt: TimeInterval = 0
    private var timer: Timer?

    init(environment: Environment) { self.environment = environment }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        restore()
        settledAt = 0
    }

    func check() {
        let held = environment.held()
        guard plans.contains(where: { Self.isHeld($0, held) }) else {
            restore()
            if !isActive, !environment.isSecure() { environment.ended() }
            return
        }
        guard environment.isSecure() else { turnedOff = true; return }
        // It is on again when a hotkey moved the focus to another password.
        guard released == nil || turnedOff else { return }
        turnedOff = false
        released = environment.release()
    }

    private func restore() {
        guard let window = released else { return }
        released = nil
        settledAt = ProcessInfo.processInfo.systemUptime + Self.settleDelay
        environment.restore(window)
    }

    /// Measured on macOS 27: hotkeys with Command or Control get through.
    /// Side-specific ones need the event tap, which sees nothing.
    static func isWithheld(_ plan: HotKeyPlan) -> Bool {
        if !plan.sidedModifiers.isEmpty { return true }
        return plan.modifiers & UInt32(optionKey) != 0 && plan.modifiers & UInt32(cmdKey | controlKey) == 0
    }

    /// Whether the chord's modifiers are held. Shift does not count: it is
    /// needed to type a password.
    static func isHeld(_ plan: HotKeyPlan, _ held: ModifierKeyState) -> Bool {
        let families: [(Int, ModifierFamily)] = [(optionKey, .option), (controlKey, .control), (cmdKey, .command)]
        let needed = families.filter { plan.modifiers & UInt32($0.0) != 0 }.map(\.1)
        return !needed.isEmpty && needed.allSatisfy { family in
            if let side = plan.sidedModifiers.first(where: { $0.family == family }) { return held.contains(side) }
            return held.pressed.contains { $0.family == family }
        }
    }
}

private func TrimWMHotKeyHandler(_: EventHandlerCallRef?, event: EventRef?, userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout.size(ofValue: id), nil, &id)
    guard status == noErr else { return status }
    Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue().fire(id.id)
    return noErr
}

private func TrimWMSidedHotKeyHandler(
    _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let manager = Unmanaged<HotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        manager.reenableSidedTap()
        return Unmanaged.passUnretained(event)
    }
    return manager.handleSided(event) ? nil : Unmanaged.passUnretained(event)
}

/// Runs the event taps' callbacks. The system waits for an active tap before
/// it delivers an event, so on the main thread any pause there, as for an app
/// that does not answer, would hold up the mouse and keyboard of every app.
private final class EventTapThread: @unchecked Sendable {
    static let shared = EventTapThread()
    private var runLoop: CFRunLoop!

    private init() {
        let started = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            // A run loop without a source would return at once.
            var context = CFRunLoopSourceContext()
            CFRunLoopAddSource(runLoop, CFRunLoopSourceCreate(nil, 0, &context), .commonModes)
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "de.cornz.TrimWM.event-taps"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
    }

    func add(_ tap: CFMachPort) {
        CFRunLoopAddSource(runLoop, CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopWakeUp(runLoop)
    }

    /// Invalidating the port also removes its run loop source.
    func remove(_ tap: CFMachPort) {
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
    }
}

final class HotKeyManager: @unchecked Sendable {
    var onCommand: (@Sendable (WMCommand) -> Void)?
    private var handler: EventHandlerRef?
    private var references: [EventHotKeyRef] = []
    private var commands: [UInt32: WMCommand] = [:]
    private var plans: [HotKeyPlan] = []
    /// Guards the sided plans and tap, which the tap's thread reads.
    private let lock = NSLock()
    private var sidedPlans: [HotKeyPlan] = []
    private var sidedTap: CFMachPort?
    private var handlerStatus: OSStatus = noErr

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        handlerStatus = InstallEventHandler(GetApplicationEventTarget(), TrimWMHotKeyHandler, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    deinit {
        references.forEach { UnregisterEventHotKey($0) }
        stopSidedTap()
        if let handler { RemoveEventHandler(handler) }
    }

    func register(_ bindings: [Binding]) throws {
        guard handlerStatus == noErr, handler != nil else { throw HotKeyError.carbon(handlerStatus) }
        let requested = try bindings.map(HotKeyPlanner.plan)
        guard requested != plans else { return }
        let previous = plans
        removeRegistrations()
        do {
            let installed = try install(requested)
            references = installed.0
            commands = installed.1
            plans = requested
        } catch {
            if let restored = try? install(previous) {
                references = restored.0
                commands = restored.1
                plans = previous
            }
            throw error
        }
    }

    func unregister() {
        removeRegistrations()
        plans.removeAll()
    }

    /// Side-specific chords left out because macOS refused their event tap,
    /// usually for missing Input Monitoring access. The other hotkeys stay.
    var unavailableChords: [String] {
        lock.withLock { sidedTap == nil ? sidedPlans.map(\.chord) : [] }
    }

    /// Asks for the refused event tap again, as once access was granted.
    func retryUnavailable() {
        startSidedTapIfNeeded()
    }

    private func install(_ plans: [HotKeyPlan]) throws -> ([EventHotKeyRef], [UInt32: WMCommand]) {
        var newReferences: [EventHotKeyRef] = []
        var newCommands: [UInt32: WMCommand] = [:]
        let carbonPlans = plans.filter { $0.sidedModifiers.isEmpty }
        for (offset, plan) in carbonPlans.enumerated() {
            let id = UInt32(offset + 1)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(plan.keyCode, plan.modifiers, EventHotKeyID(signature: 0x43575A32, id: id), GetApplicationEventTarget(), 0, &reference)
            guard status == noErr, let reference else {
                newReferences.forEach { UnregisterEventHotKey($0) }
                throw HotKeyError.carbon(status)
            }
            newReferences.append(reference)
            newCommands[id] = plan.command
        }
        lock.withLock { sidedPlans = plans.filter { !$0.sidedModifiers.isEmpty } }
        startSidedTapIfNeeded()
        return (newReferences, newCommands)
    }

    private func removeRegistrations() {
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        commands.removeAll()
        lock.withLock { sidedPlans.removeAll() }
        stopSidedTap()
    }

    private func startSidedTapIfNeeded() {
        guard lock.withLock({ sidedTap == nil && !sidedPlans.isEmpty }) else { return }
        let events = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: events,
            callback: TrimWMSidedHotKeyHandler,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        lock.withLock { sidedTap = tap }
        EventTapThread.shared.add(tap)
    }

    private func stopSidedTap() {
        let tap = lock.withLock {
            defer { sidedTap = nil }
            return sidedTap
        }
        if let tap { EventTapThread.shared.remove(tap) }
    }

    fileprivate func fire(_ id: UInt32) {
        if let command = commands[id] { onCommand?(command) }
    }

    fileprivate func handleSided(_ event: CGEvent) -> Bool {
        let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = SidedHotKeyMatcher.carbonModifiers(from: event.flags)
        guard let plan = SidedHotKeyMatcher.match(
            keyCode: keyCode,
            modifiers: modifiers,
            state: ModifierKeyState(flags: event.flags),
            plans: lock.withLock { sidedPlans }
        ) else { return false }
        onCommand?(plan.command)
        return true
    }

    fileprivate func reenableSidedTap() {
        if let tap = lock.withLock({ sidedTap }) { CGEvent.tapEnable(tap: tap, enable: true) }
    }
}

private func TrimWMMouseCallback(
    _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<MouseFocusMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        monitor.reenable()
        return Unmanaged.passUnretained(event)
    }
    return monitor.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
}

struct MouseTargetState {
    private var surfaces: [MouseSurface] = []
    private var columnDraggable: Set<WindowToken> = []
    private var last: WindowToken?

    mutating func update(
        _ values: [WindowToken: CGRect],
        frontToBack: [MouseSurface],
        columnDraggable: Set<WindowToken> = []
    ) {
        let ordered = frontToBack.compactMap { surface -> MouseSurface? in
            guard let token = surface.token else { return surface }
            return values[token].map { MouseSurface(token: token, frame: $0) }
        }
        let known = Set(frontToBack.compactMap(\.token))
        surfaces = ordered + values
            .filter { !known.contains($0.key) }
            .sorted { $0.key < $1.key }
            .map { MouseSurface(token: $0.key, frame: $0.value) }
        self.columnDraggable = columnDraggable
    }

    mutating func moved(to point: CGPoint) -> WindowToken? {
        let candidate = target(at: point)
        guard candidate != last else { return nil }
        last = candidate
        return candidate
    }

    mutating func refreshed(at point: CGPoint) -> WindowToken? {
        let candidate = target(at: point)
        last = candidate
        return candidate
    }

    func target(at point: CGPoint) -> WindowToken? {
        surfaces.first(where: { $0.frame.contains(point) })?.token
    }

    func frame(of window: WindowToken) -> CGRect? {
        surfaces.first(where: { $0.token == window })?.frame
    }

    func columnDragTarget(at point: CGPoint) -> WindowToken? {
        target(at: point).flatMap { columnDraggable.contains($0) ? $0 : nil }
    }

    mutating func reset() {
        surfaces.removeAll()
        columnDraggable.removeAll()
        last = nil
    }
}

struct MouseResizeStep: Equatable, Sendable {
    let direction: Direction
    let pixels: CGFloat
}

enum MouseColumnDragFeedback: Equatable, Sendable {
    case active(target: WindowToken?)
    case inactive
}

enum MouseResizePlanner {
    static func step(for delta: CGPoint) -> MouseResizeStep? {
        guard abs(delta.x) > 0.5 || abs(delta.y) > 0.5 else { return nil }
        if abs(delta.x) >= abs(delta.y) {
            return MouseResizeStep(direction: delta.x < 0 ? .left : .right, pixels: delta.x)
        }
        return MouseResizeStep(direction: delta.y < 0 ? .up : .down, pixels: delta.y)
    }
}

enum MouseColumnDragPlanner {
    static func crossedMidpoint(source: CGRect, target: CGRect, pointer: CGPoint) -> Bool {
        let horizontal = abs(target.midX - source.midX) >= abs(target.midY - source.midY)
        if horizontal {
            return target.midX > source.midX ? pointer.x >= target.midX : pointer.x <= target.midX
        }
        return target.midY > source.midY ? pointer.y >= target.midY : pointer.y <= target.midY
    }
}

struct MouseSurface: Equatable, Sendable {
    let token: WindowToken?
    let frame: CGRect
}

final class MouseFocusMonitor: @unchecked Sendable {
    var onWindow: (@Sendable (WindowToken) -> Void)?
    var onResize: (@Sendable (WindowToken, Direction, CGFloat) -> Void)?
    var onColumnMove: (@Sendable (WindowToken, WindowToken) -> Void)?
    var onColumnDragFeedback: (@Sendable (MouseColumnDragFeedback) -> Void)?
    private let lock = NSLock()
    private var state = MouseTargetState()
    private var resize: (window: WindowToken, point: CGPoint)?
    private var columnDrag: (window: WindowToken, lastTarget: WindowToken?)?
    private var focusesOnMove = true
    private var tap: CFMachPort?

    @discardableResult
    func start(focusesOnMove: Bool) -> Bool {
        let isRunning = lock.withLock {
            self.focusesOnMove = focusesOnMove
            return tap != nil
        }
        guard !isRunning else { return true }
        let events = [
            CGEventType.mouseMoved,
            .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            .rightMouseDown, .rightMouseDragged, .rightMouseUp,
        ]
            .reduce(CGEventMask()) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: events, callback: TrimWMMouseCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        lock.withLock { self.tap = tap }
        EventTapThread.shared.add(tap)
        return true
    }

    func stop() {
        let (tap, wasDragging) = lock.withLock {
            let result = (self.tap, columnDrag != nil)
            state.reset(); resize = nil; columnDrag = nil; self.tap = nil
            return result
        }
        if let tap { EventTapThread.shared.remove(tap) }
        if wasDragging { onColumnDragFeedback?(.inactive) }
    }

    func update(
        _ frames: [WindowToken: CGRect],
        frontToBack: [MouseSurface],
        columnDraggable: Set<WindowToken> = []
    ) {
        lock.withLock {
            state.update(frames, frontToBack: frontToBack, columnDraggable: columnDraggable)
        }
    }

    func targetAfterLayoutChange() -> WindowToken? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        return lock.withLock {
            focusesOnMove ? state.refreshed(at: point) : nil
        }
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .mouseMoved:
            let target = lock.withLock { focusesOnMove ? state.moved(to: event.location) : nil }
            if let target { onWindow?(target) }
            return false
        case .leftMouseDown:
            guard event.flags.contains(.maskAlternate) else { return false }
            let target = lock.withLock { () -> WindowToken? in
                guard let target = state.columnDragTarget(at: event.location) else { return nil }
                columnDrag = (target, nil)
                return target
            }
            if let target {
                onWindow?(target)
                onColumnDragFeedback?(.active(target: nil))
            }
            return target != nil
        case .leftMouseDragged:
            let result = lock.withLock {
                () -> (move: (WindowToken, WindowToken)?, feedback: MouseColumnDragFeedback?) in
                guard var active = columnDrag else { return (nil, nil) }
                guard let target = state.columnDragTarget(at: event.location) else {
                    return (nil, .active(target: nil))
                }
                guard target != active.window else {
                    active.lastTarget = nil
                    columnDrag = active
                    return (nil, .active(target: nil))
                }
                guard target != active.lastTarget,
                      let sourceFrame = state.frame(of: active.window),
                      let targetFrame = state.frame(of: target),
                      MouseColumnDragPlanner.crossedMidpoint(
                        source: sourceFrame,
                        target: targetFrame,
                        pointer: event.location
                      )
                else { return (nil, .active(target: target)) }
                active.lastTarget = target
                columnDrag = active
                return ((active.window, target), .active(target: target))
            }
            if let feedback = result.feedback { onColumnDragFeedback?(feedback) }
            if let (window, target) = result.move { onColumnMove?(window, target) }
            return result.feedback != nil
        case .leftMouseUp:
            let result = lock.withLock { () -> (handled: Bool, move: (WindowToken, WindowToken)?) in
                guard let active = columnDrag else { return (false, nil) }
                defer { columnDrag = nil }
                guard let target = state.columnDragTarget(at: event.location),
                      target != active.window,
                      target != active.lastTarget
                else { return (true, nil) }
                return (true, (active.window, target))
            }
            if let (window, target) = result.move { onColumnMove?(window, target) }
            if result.handled { onColumnDragFeedback?(.inactive) }
            return result.handled
        case .rightMouseDown:
            guard event.flags.contains(.maskAlternate) else { return false }
            let target = lock.withLock { () -> WindowToken? in
                guard let target = state.target(at: event.location) else { return nil }
                resize = (target, event.location)
                return target
            }
            if let target { onWindow?(target) }
            return target != nil
        case .rightMouseDragged:
            let update = lock.withLock { () -> (WindowToken, MouseResizeStep)? in
                guard let active = resize else { return nil }
                let delta = CGPoint(x: event.location.x - active.point.x, y: event.location.y - active.point.y)
                resize = (active.window, event.location)
                return MouseResizePlanner.step(for: delta).map { (active.window, $0) }
            }
            if let (window, step) = update { onResize?(window, step.direction, step.pixels) }
            return update != nil
        case .rightMouseUp:
            return lock.withLock {
                let wasResizing = resize != nil
                resize = nil
                return wasResizing
            }
        default:
            return false
        }
    }

    fileprivate func reenable() {
        let (tap, wasDragging) = lock.withLock {
            defer { columnDrag = nil }
            return (self.tap, columnDrag != nil)
        }
        if wasDragging { onColumnDragFeedback?(.inactive) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }
}
