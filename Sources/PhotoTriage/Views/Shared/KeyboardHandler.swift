import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Public extension used by views

extension View {
    /// Installs a keyboard handler for the lifetime this view is on screen.
    ///
    /// - macOS: a local `NSEvent` monitor. Events that are handled (handler returns true) are
    ///   consumed so macOS never plays the error beep.
    /// - iPadOS: a first-responder view that receives hardware-keyboard presses.
    func focusedKeyboardHandler(_ handler: @escaping (KeyAction) -> Bool) -> some View {
        modifier(FocusedKeyboardHandler(onKeyPress: handler))
    }
}

/// One key press, reduced to what shortcut matching needs on either platform.
struct KeyStroke: Equatable {
    /// `keyCode` for keys that are not one of the named special keys
    static let noKeyCode: UInt16 = 0xFFFF

    /// Characters ignoring modifiers, lowercased
    let key: String
    /// macOS virtual key code for the special keys (arrows, return, escape, space, delete, tab,
    /// backtick); `noKeyCode` otherwise. iPadOS presses are translated to the same codes.
    let keyCode: UInt16
    let modifiers: EventModifiers

    /// Binding-style name of the key ("left", "return", "k", …) as stored in `KeyBinding.key`
    var bindingKeyName: String {
        switch keyCode {
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        case 36: return "return"
        case 53: return "escape"
        case 49: return "space"
        case 51: return "delete"
        case 48: return "tab"
        default: return key
        }
    }

    /// Binding-style modifier names ("command", "shift", "option", "control")
    var bindingModifierNames: [String] {
        var names: [String] = []
        if modifiers.contains(.command) { names.append("command") }
        if modifiers.contains(.shift) { names.append("shift") }
        if modifiers.contains(.option) { names.append("option") }
        if modifiers.contains(.control) { names.append("control") }
        return names
    }
}

// MARK: - ViewModifier

struct FocusedKeyboardHandler: ViewModifier {
    @EnvironmentObject var appState: AppState
    let onKeyPress: (KeyAction) -> Bool

    func body(content: Content) -> some View {
        content.background(
            KeyMonitorView { [appState] stroke in
                handle(stroke, keyBindings: appState.keyBindings)
            }
        )
    }

    private func handle(_ stroke: KeyStroke, keyBindings: KeyBindings) -> Bool {
        for action in KeyAction.allCases {
            let binding = keyBindings.binding(for: action)
            if KeyEventMatcher.matches(binding, key: stroke.key, keyCode: stroke.keyCode, modifiers: stroke.modifiers) {
                return onKeyPress(action)
            }
        }
        return false
    }
}

/// Pure key-matching logic, separated from NSEvent so it can be unit-tested.
enum KeyEventMatcher {
    static func matches(_ binding: KeyBinding, key: String, keyCode: UInt16, modifiers: EventModifiers) -> Bool {
        let k = binding.key.lowercased()

        // Symbols like "+" need Shift on most layouts ("=" key). A binding for a symbol without
        // an explicit Shift should fire whether or not Shift was held, and "+" also accepts the
        // unshifted "=" so the zoom/grid shortcut works without reaching for Shift.
        if k.count == 1, let ch = k.first, !ch.isLetter, !ch.isNumber, !binding.eventModifiers.contains(.shift) {
            let mods = modifiers.subtracting(.shift)
            guard binding.eventModifiers == mods else { return false }
            if k == "+" { return key == "+" || key == "=" }
            if k == "-" { return key == "-" || key == "_" }
            return key == k
        }

        guard binding.eventModifiers == modifiers else { return false }
        switch keyCode {
        case 123 where k == "left"   || k == "leftarrow":  return true
        case 124 where k == "right"  || k == "rightarrow": return true
        case 125 where k == "down"   || k == "downarrow":  return true
        case 126 where k == "up"     || k == "uparrow":    return true
        case 36  where k == "return" || k == "enter":      return true
        case 53  where k == "escape" || k == "esc":        return true
        case 49  where k == "space":                       return true
        case 51  where k == "delete" || k == "backspace":  return true
        default: break
        }
        return key == k
    }
}

#if os(macOS)

extension KeyStroke {
    init?(_ event: NSEvent) {
        guard let characters = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        var modifiers: EventModifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.shift)   { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.option)  { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        self.init(key: characters, keyCode: event.keyCode, modifiers: modifiers)
    }
}

// MARK: - NSViewRepresentable

/// Zero-size NSView that installs a local key-down monitor for the lifetime it is in a window.
/// Local monitors fire before the responder chain, so returning nil consumes the event
/// and prevents the system error beep.
struct KeyMonitorView: NSViewRepresentable {
    let handler: (KeyStroke) -> Bool

    func makeNSView(context: Context) -> KeyMonitorNSView {
        let v = KeyMonitorNSView()
        v.handler = handler
        return v
    }

    func updateNSView(_ nsView: KeyMonitorNSView, context: Context) {
        nsView.handler = handler
    }

    class KeyMonitorNSView: NSView {
        var handler: ((KeyStroke) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { installMonitor() } else { removeMonitor() }
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                // Only handle keys aimed at our window (not Settings), and never while the user
                // is typing into a text field.
                guard let self, let window = self.window, event.window === window,
                      !(window.firstResponder is NSText),
                      let stroke = KeyStroke(event) else { return event }
                return (self.handler?(stroke) == true) ? nil : event
            }
        }

        private func removeMonitor() {
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        }

        deinit { removeMonitor() }
    }
}

// MARK: - Hold-key monitor

/// Zero-size background view that tracks key-down and key-up for a single key code.
/// Sets `isPressed` to true while the key is held, false when released.
struct HoldKeyMonitor: NSViewRepresentable {
    let keyCode: UInt16
    @Binding var isPressed: Bool

    func makeNSView(context: Context) -> HoldKeyNSView {
        let v = HoldKeyNSView()
        v.keyCode = keyCode
        v.onDown = { isPressed = true }
        v.onUp   = { isPressed = false }
        return v
    }

    func updateNSView(_ nsView: HoldKeyNSView, context: Context) {
        nsView.onDown = { isPressed = true }
        nsView.onUp   = { isPressed = false }
    }

    class HoldKeyNSView: NSView {
        var keyCode: UInt16 = 0
        var onDown: (() -> Void)?
        var onUp:   (() -> Void)?
        private var downMonitor: Any?
        private var upMonitor:   Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { install() } else { remove() }
        }

        private func install() {
            guard downMonitor == nil else { return }
            downMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.keyCode == self.keyCode, !event.isARepeat else { return event }
                DispatchQueue.main.async { self.onDown?() }
                return nil  // consume — prevents system beep
            }
            upMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                guard let self, event.keyCode == self.keyCode else { return event }
                DispatchQueue.main.async { self.onUp?() }
                return nil
            }
        }

        private func remove() {
            if let m = downMonitor { NSEvent.removeMonitor(m); downMonitor = nil }
            if let m = upMonitor   { NSEvent.removeMonitor(m); upMonitor   = nil }
        }

        deinit { remove() }
    }
}

#else

// MARK: - iPadOS hardware keyboard

extension KeyStroke {
    /// Translate a UIKit key press. Returns nil for bare modifier keys.
    init?(_ key: UIKey) {
        let code: UInt16
        switch key.keyCode {
        case .keyboardLeftArrow:            code = 123
        case .keyboardRightArrow:           code = 124
        case .keyboardDownArrow:            code = 125
        case .keyboardUpArrow:              code = 126
        case .keyboardReturnOrEnter, .keypadEnter: code = 36
        case .keyboardEscape:               code = 53
        case .keyboardSpacebar:             code = 49
        case .keyboardDeleteOrBackspace:    code = 51
        case .keyboardTab:                  code = 48
        case .keyboardGraveAccentAndTilde:  code = 50
        case .keyboardLeftShift, .keyboardRightShift, .keyboardLeftControl, .keyboardRightControl,
             .keyboardLeftAlt, .keyboardRightAlt, .keyboardLeftGUI, .keyboardRightGUI, .keyboardCapsLock:
            return nil
        default:                            code = KeyStroke.noKeyCode
        }
        var modifiers: EventModifiers = []
        if key.modifierFlags.contains(.command)   { modifiers.insert(.command) }
        if key.modifierFlags.contains(.shift)     { modifiers.insert(.shift) }
        if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
        if key.modifierFlags.contains(.control)   { modifiers.insert(.control) }
        self.init(key: key.charactersIgnoringModifiers.lowercased(), keyCode: code, modifiers: modifiers)
    }
}

extension UIResponder {
    private weak static var foundFirstResponder: UIResponder?

    /// The app's current first responder, if any.
    static var currentFirstResponder: UIResponder? {
        foundFirstResponder = nil
        UIApplication.shared.sendAction(#selector(reportAsFirstResponder(_:)), to: nil, from: nil, for: nil)
        return foundFirstResponder
    }

    @objc private func reportAsFirstResponder(_ sender: Any?) {
        UIResponder.foundFirstResponder = self
    }
}

/// Handlers for keys whose *held* state matters (see `HoldKeyMonitor`), keyed by key code.
@MainActor
final class HeldKeyRegistry {
    static let shared = HeldKeyRegistry()
    var handlers: [UInt16: (Bool) -> Void] = [:]
}

/// Zero-size view that becomes first responder so it receives hardware-keyboard presses.
/// Presses it does not handle continue up the responder chain (menu commands, system keys).
struct KeyMonitorView: UIViewRepresentable {
    let handler: (KeyStroke) -> Bool

    func makeUIView(context: Context) -> KeyMonitorUIView {
        let v = KeyMonitorUIView()
        v.handler = handler
        return v
    }

    func updateUIView(_ uiView: KeyMonitorUIView, context: Context) {
        uiView.handler = handler
        uiView.claimKeyboardFocus()
    }

    final class KeyMonitorUIView: UIView {
        var handler: ((KeyStroke) -> Bool)?
        private var observers: [NSObjectProtocol] = []

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil else { return }
            claimKeyboardFocus()
            // Focus is dropped when sheets, alerts or the Files picker come and go — take it back
            for name in [UIApplication.didBecomeActiveNotification, UIWindow.didBecomeKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.claimKeyboardFocus() }
                })
            }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            claimKeyboardFocus(after: 0.4)
            return resigned
        }

        /// Become first responder unless something else (a text field, the shortcut recorder)
        /// currently owns the keyboard.
        func claimKeyboardFocus(after delay: TimeInterval = 0) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.window != nil, !self.isFirstResponder,
                      UIResponder.currentFirstResponder == nil else { return }
                self.becomeFirstResponder()
            }
        }

        /// True while a sheet, alert or picker covers the view — keys must not act behind it.
        private var isCovered: Bool {
            window?.rootViewController?.presentedViewController != nil
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled = Set<UIPress>()
            for press in presses {
                guard !isCovered, let key = press.key, let stroke = KeyStroke(key) else {
                    unhandled.insert(press)
                    continue
                }
                if let hold = HeldKeyRegistry.shared.handlers[stroke.keyCode] {
                    hold(true)
                } else if handler?(stroke) != true {
                    unhandled.insert(press)
                }
            }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            releaseHeldKeys(presses)
            super.pressesEnded(presses, with: event)
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            releaseHeldKeys(presses)
            super.pressesCancelled(presses, with: event)
        }

        private func releaseHeldKeys(_ presses: Set<UIPress>) {
            for press in presses {
                if let key = press.key, let stroke = KeyStroke(key),
                   let hold = HeldKeyRegistry.shared.handlers[stroke.keyCode] {
                    hold(false)
                }
            }
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

// MARK: - Hold-key monitor

/// Tracks key-down and key-up for a single key code (macOS virtual key numbering, see
/// `KeyStroke.keyCode`). The presses themselves arrive through `KeyMonitorView`.
struct HoldKeyMonitor: View {
    let keyCode: UInt16
    @Binding var isPressed: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { HeldKeyRegistry.shared.handlers[keyCode] = { isPressed = $0 } }
            .onDisappear {
                HeldKeyRegistry.shared.handlers[keyCode] = nil
                isPressed = false
            }
    }
}

#endif
