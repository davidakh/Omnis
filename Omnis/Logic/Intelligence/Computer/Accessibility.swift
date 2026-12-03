import AppKit
import ApplicationServices

/// The Accessibility permission, which reading and operating other apps needs.
enum AccessibilityPermission {
    private static var hasPromptedThisLaunch = false

    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Returns whether access is granted. If it isn't, shows the system prompt once per launch.
    @discardableResult
    static func ensure() -> Bool {
        if isGranted { return true }
        if !hasPromptedThisLaunch {
            hasPromptedThisLaunch = true
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        return false
    }

    /// The Privacy & Security pane where Accessibility is granted.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
}

/// One control or piece of text in an app's window, as read through Accessibility.
private struct ElementInfo {
    var role: String
    var subrole: String?
    var title: String?
    var label: String?
    var value: String?
    var placeholder: String?
    /// The tooltip, which is often the only name an icon button has.
    var help: String?
    var enabled: Bool
    var selected: Bool
    var children: [AXUIElement]
}

/// Reads apps' windows into numbered lists of controls and operates those controls. The
/// numbers are only good until the next reading: each `read` starts over.
@MainActor
final class AccessibilityReader {
    /// The controls from the latest reading, by number.
    private var elements: [Int: AXUIElement] = [:]
    /// How the latest reading named each control ("button \"Send\""), for describing actions.
    private(set) var names: [Int: String] = [:]

    /// Most controls listed in one reading, so it fits the model's context.
    let maxControls: Int
    private static let maxTexts = 60
    private static let maxNodes = 4_000
    private static let maxDepth = 30
    private static let textLength = 100

    init(maxControls: Int) {
        self.maxControls = maxControls
    }

    // MARK: - Apps

    /// The app the user is working in: the frontmost one that isn't Omnis.
    static var frontmostApp: NSRunningApplication? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own { return app }
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.processIdentifier != own && $0.isActive
        }
    }

    static func runningApp(named name: String) -> NSRunningApplication? {
        let wanted = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return apps.first { $0.localizedName?.lowercased() == wanted }
            ?? apps.first { $0.localizedName?.lowercased().contains(wanted) == true }
    }

    /// An installed app by name ("Messages", "Safari"), in the usual Applications folders.
    static func installedApp(named name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        let folders = [
            "/Applications", "/Applications/Utilities", "/System/Applications",
            "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"
        ]
        var partial: URL?
        for folder in folders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".app") {
                let appName = item.dropLast(4).lowercased()
                if appName == wanted { return URL(filePath: folder).appending(path: item) }
                if partial == nil, appName.contains(wanted) { partial = URL(filePath: folder).appending(path: item) }
            }
        }
        return partial
    }

    // MARK: - Reading

    /// The app's front window (and any menu it has open) as a numbered list of controls,
    /// with the text around them.
    func read(_ app: NSRunningApplication) -> String {
        elements = [:]
        names = [:]
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
        let appName = app.localizedName ?? String(localized: "the app")

        var lines: [String] = []
        var walk = Walk(focused: Self.element(root, "AXFocusedUIElement"))
        // An open menu (a context or pop-up menu) is what the user would act on next.
        for child in Self.children(of: root) where Self.string(child, "AXRole") == "AXMenu" {
            lines.append("Open menu:")
            visit(child, depth: 1, into: &lines, walk: &walk)
        }

        let window: AXUIElement? = Self.element(root, "AXFocusedWindow")
            ?? Self.element(root, "AXMainWindow")
            ?? Self.elements(root, "AXWindows").first
        guard let window else {
            return lines.isEmpty ? "\(appName) has no window open." : "\(appName):\n" + lines.joined(separator: "\n")
        }
        let title = Self.string(window, "AXTitle").flatMap { $0.isEmpty ? nil : $0 }
        let others = Self.elements(root, "AXWindows")
            .compactMap { Self.string($0, "AXTitle") }
            .filter { !$0.isEmpty && $0 != title }
        var header = "\(appName), window \(title.map { "\"\($0)\"" } ?? "(untitled)")"
        if !others.isEmpty { header += "; other windows: " + others.prefix(5).map { "\"\($0)\"" }.joined(separator: ", ") }
        // The menus to choose from with `menu`, so menu paths aren't guessed.
        let menus = Self.menuBarTitles(root)
        if !menus.isEmpty { header += "\nMenu bar: " + menus.joined(separator: ", ") }

        visit(window, depth: 0, into: &lines, walk: &walk)
        if walk.truncated { lines.append("(more not shown; scroll to see more)") }
        if elements.isEmpty && lines.isEmpty { lines.append("(nothing readable in this window)") }
        return header + ":\n" + lines.joined(separator: "\n")
    }

    private struct Walk {
        /// The element with keyboard focus, marked in the listing.
        var focused: AXUIElement?
        var nodes = 0
        var texts = 0
        var truncated = false
    }

    private func visit(_ element: AXUIElement, depth: Int, into lines: inout [String], walk: inout Walk) {
        guard depth <= Self.maxDepth, walk.nodes < Self.maxNodes else { walk.truncated = true; return }
        walk.nodes += 1
        guard let info = Self.info(of: element) else { return }

        if let kind = Self.kind(of: element, info) {
            guard elements.count < maxControls else { walk.truncated = true; return }
            let number = elements.count + 1
            var name = kind
            let label = info.role == "AXRow"
                ? rowLabel(element)
                : Self.firstNonEmpty(info.title, info.label, info.placeholder, info.help, info.subrole.flatMap { Self.subroleNames[$0] })
            if let label { name += " \"\(Self.short(label))\"" }
            var line = "[\(number)] \(name)"
            if let value = info.value, !value.isEmpty, info.role != "AXRow" {
                if Self.toggleRoles.contains(info.role) {
                    line += value == "1" ? " (on)" : value == "0" ? " (off)" : " = \"\(Self.short(value))\""
                } else {
                    line += " = \"\(Self.short(value))\""
                }
            }
            if info.selected { line += " (selected)" }
            if let focused = walk.focused, CFEqual(focused, element) { line += " (focused)" }
            if !info.enabled { line += " (disabled)" }
            elements[number] = element
            names[number] = name
            lines.append(String(repeating: "  ", count: min(depth, 6)) + line)
            // A row's own text is in its label; menus and pop-ups list their items once opened.
            if ["AXRow", "AXPopUpButton", "AXMenuButton"].contains(info.role) { return }
        } else if Self.textRoles.contains(info.role), walk.texts < Self.maxTexts,
                  let text = info.value ?? info.title ?? info.label, !text.isEmpty {
            walk.texts += 1
            lines.append(String(repeating: "  ", count: min(depth, 6)) + Self.short(text))
        }
        for child in info.children {
            visit(child, depth: depth + 1, into: &lines, walk: &walk)
        }
    }

    /// The text inside a list or table row, which is what it shows ("Anna · Running late").
    private func rowLabel(_ row: AXUIElement) -> String {
        var texts: [String] = []
        func collect(_ element: AXUIElement, depth: Int) {
            guard depth < 6, texts.count < 4, let info = Self.info(of: element) else { return }
            if Self.textRoles.contains(info.role) || info.role == "AXTextField",
               let text = info.value ?? info.title ?? info.label, !text.isEmpty {
                texts.append(text)
            }
            info.children.forEach { collect($0, depth: depth + 1) }
        }
        collect(row, depth: 0)
        return texts.joined(separator: " · ")
    }

    /// Roles listed as numbered controls, and what they're called.
    private static let controlKinds: [String: String] = [
        "AXButton": "button", "AXCheckBox": "checkbox", "AXRadioButton": "option",
        "AXPopUpButton": "pop-up menu", "AXMenuButton": "menu button", "AXComboBox": "combo box",
        "AXTextField": "text field", "AXTextArea": "text area", "AXLink": "link",
        "AXSlider": "slider", "AXIncrementor": "stepper", "AXMenuItem": "menu item",
        "AXDisclosureTriangle": "disclosure", "AXRow": "row", "AXSegmentedControl": "segmented control"
    ]
    /// Roles whose text is listed (unnumbered) for context.
    private static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
    /// Roles whose value is on or off.
    private static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch"]
    /// Roles that are only controls when they take a press: clickable cards, icons and cells.
    private static let pressableKinds: [String: String] = ["AXGroup": "item", "AXImage": "image", "AXCell": "cell"]
    /// Names for unlabeled window buttons.
    private static let subroleNames: [String: String] = [
        "AXCloseButton": "close window", "AXMinimizeButton": "minimize", "AXZoomButton": "zoom",
        "AXFullScreenButton": "full screen", "AXToolbarButton": "toolbar"
    ]

    /// What a numbered control is called ("button", "search field"), or nil for elements that
    /// aren't controls.
    private static func kind(of element: AXUIElement, _ info: ElementInfo) -> String? {
        if let kind = controlKinds[info.role] {
            return kind == "text field" && info.subrole == "AXSearchField" ? "search field" : kind
        }
        if info.role == "AXSwitch" { return "switch" }
        // Only named ones, so the listing isn't filled with layout groups.
        guard let kind = pressableKinds[info.role],
              firstNonEmpty(info.title, info.label, info.help) != nil,
              actions(of: element).contains("AXPress") else { return nil }
        return kind
    }

    private static func actions(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private static func firstNonEmpty(_ candidates: String?...) -> String? {
        candidates.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    /// The menu bar's menus, after the Apple menu ("File", "Edit", "View"…).
    private static func menuBarTitles(_ root: AXUIElement) -> [String] {
        guard let bar = element(root, "AXMenuBar") else { return [] }
        return children(of: bar).dropFirst().compactMap { string($0, "AXTitle") }.filter { !$0.isEmpty }
    }

    // MARK: - Acting

    /// What control `number` is, from the latest reading ("button \"Send\"").
    func name(of number: Int) -> String? { names[number] }

    /// Presses a button, opens a menu, follows a link, or selects a row.
    func press(_ number: Int, in app: NSRunningApplication) throws {
        let element = try element(number)
        if Self.string(element, "AXRole") == "AXRow" {
            if AXUIElementSetAttributeValue(element, "AXSelected" as CFString, kCFBooleanTrue) == .success { return }
        }
        if AXUIElementPerformAction(element, "AXPress" as CFString) == .success { return }
        // Some controls don't take a press through Accessibility: click their middle instead.
        guard let frame = Self.frame(of: element) else { throw ComputerError.couldNotAct(number) }
        Self.click(at: CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Replaces a text field's contents with `text`. Web pages only notice real keystrokes, so
    /// there (and wherever the app doesn't take the value directly) it's typed instead.
    func setText(_ number: Int, to text: String, in app: NSRunningApplication) async throws {
        let element = try element(number)
        let focused = AXUIElementSetAttributeValue(element, "AXFocused" as CFString, kCFBooleanTrue) == .success
        if !Self.isInWebPage(element),
           AXUIElementSetAttributeValue(element, "AXValue" as CFString, text as CFString) == .success,
           Self.string(element, "AXValue") == text {
            return
        }
        // Focus it by clicking when Accessibility couldn't, then select what's there and type over it.
        if !focused, let frame = Self.frame(of: element) {
            Self.click(at: CGPoint(x: frame.midX, y: frame.midY))
        }
        try await Task.sleep(for: .milliseconds(150))
        try Self.pressKeys("cmd+a", to: app)
        try await Task.sleep(for: .milliseconds(50))
        Self.type(text, to: app)
    }

    /// Chooses a menu bar item by its path, like "File > New Window". When a name doesn't
    /// match, the error lists what that menu does hold.
    func chooseMenu(_ path: String, in app: NSRunningApplication) throws {
        let titles = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard !titles.isEmpty else { throw ComputerError.noSuchMenu(path, available: []) }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard var current: AXUIElement = Self.element(root, "AXMenuBar") else {
            throw ComputerError.noSuchMenu(path, available: [])
        }
        for title in titles {
            // A menu bar item or menu item holds its items in a menu child.
            let items = Self.children(of: current).flatMap { child in
                Self.string(child, "AXRole") == "AXMenu" ? Self.children(of: child) : [child]
            }
            // Menu titles often end in "…", which the model may leave off.
            func normalized(_ element: AXUIElement) -> String {
                (Self.string(element, "AXTitle") ?? "").lowercased()
                    .replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
                    .trimmingCharacters(in: .whitespaces)
            }
            let wanted = title.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespaces)
            let match = items.first { normalized($0) == wanted }
                ?? items.first { normalized($0).hasPrefix(wanted) }
                ?? items.first { normalized($0).contains(wanted) }
            guard let match else {
                let available = items.compactMap { Self.string($0, "AXTitle") }.filter { !$0.isEmpty }
                throw ComputerError.noSuchMenu(path, available: available)
            }
            current = match
        }
        if (Self.info(of: current)?.enabled ?? true) == false { throw ComputerError.menuDisabled(path) }
        guard AXUIElementPerformAction(current, "AXPress" as CFString) == .success else {
            throw ComputerError.noSuchMenu(path, available: [])
        }
    }

    /// Scrolls the app's front window (or, given a control, the area it's in) up or down by
    /// about a screenful.
    func scroll(down: Bool, around number: Int?, in app: NSRunningApplication) throws {
        let target: AXUIElement
        if let number {
            target = try element(number)
        } else {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            guard let window = Self.element(root, "AXFocusedWindow") ?? Self.element(root, "AXMainWindow") else {
                throw ComputerError.noApp
            }
            target = window
        }
        guard let frame = Self.frame(of: target) else { throw ComputerError.couldNotAct(number ?? 0) }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let source = CGEventSource(stateID: .hidSystemState)
        // Several small steps, as a trackpad sends, which every app handles.
        for _ in 0..<6 {
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: down ? -5 : 5, wheel2: 0, wheel3: 0
            ) else { continue }
            event.location = point
            event.post(tap: .cghidEventTap)
        }
    }

    /// Whether the element is part of a web page (in a browser or a web view).
    private static func isInWebPage(_ element: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<40 {
            guard let parent = Self.element(current, "AXParent") else { return false }
            if string(parent, "AXRole") == "AXWebArea" { return true }
            current = parent
        }
        return false
    }

    private func element(_ number: Int) throws -> AXUIElement {
        guard let element = elements[number] else { throw ComputerError.noSuchControl(number) }
        return element
    }

    // MARK: - Keyboard and mouse

    /// Presses a key or shortcut ("return", "cmd+n", "cmd+shift+t") in the app.
    static func pressKeys(_ keys: String, to app: NSRunningApplication) throws {
        let parts = keys.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, let code = keyCodes[keyName] else { throw ComputerError.unknownKeys(keys) }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "option", "opt", "alt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: throw ComputerError.unknownKeys(keys)
            }
        }
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            event.postToPid(app.processIdentifier)
        }
    }

    /// Types `text` into whatever has focus in the app.
    static func type(_ text: String, to app: NSRunningApplication) {
        let source = CGEventSource(stateID: .hidSystemState)
        let characters = Array(text.utf16)
        // Events carry a limited number of characters each.
        for start in stride(from: 0, to: characters.count, by: 16) {
            let chunk = Array(characters[start..<min(start + 16, characters.count)])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.postToPid(app.processIdentifier)
            }
        }
    }

    private static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    /// Virtual key codes on a US keyboard layout.
    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
        "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 76, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126
    ]

    // MARK: - Attributes

    private static let infoAttributes = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXPlaceholderValue",
        "AXEnabled", "AXChildren", "AXHelp", "AXSelected"
    ] as CFArray

    private static func info(of element: AXUIElement) -> ElementInfo? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, infoAttributes, [], &values) == .success,
              let values = values as? [AnyObject], values.count == 10,
              let role = values[0] as? String else { return nil }
        return ElementInfo(
            role: role,
            subrole: values[1] as? String,
            title: values[2] as? String,
            label: values[3] as? String,
            value: describe(values[4]),
            placeholder: values[5] as? String,
            help: values[8] as? String,
            enabled: (values[6] as? Bool) ?? true,
            selected: (values[9] as? Bool) ?? false,
            children: (values[7] as? [AXUIElement]) ?? []
        )
    }

    /// A value as text: strings as they are, checkboxes as on or off, numbers as numbers.
    private static func describe(_ value: AnyObject) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        elements(element, "AXChildren")
    }

    /// An element's frame in screen coordinates (top-left origin, as events use).
    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXPosition" as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, "AXSize" as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func short(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > textLength ? String(flat.prefix(textLength)) + "…" : flat
    }
}

enum ComputerError: LocalizedError {
    case noSuchControl(Int)
    case couldNotAct(Int)
    /// With the items the menu does hold where the path stopped matching.
    case noSuchMenu(String, available: [String])
    case menuDisabled(String)
    case unknownKeys(String)
    case noSuchApp(String)
    case noApp

    var errorDescription: String? {
        switch self {
        case .noSuchControl(let number): "There's no control [\(number)] on the screen now. Use a number from the current screen."
        case .couldNotAct(let number): "Control [\(number)] didn't respond."
        case .noSuchMenu(let path, let available) where !available.isEmpty:
            "There's no menu item \"\(path)\". That menu has: " + available.prefix(40).joined(separator: ", ")
        case .noSuchMenu(let path, _): "There's no menu item \"\(path)\". Use the names in the menu bar list."
        case .menuDisabled(let path): "\"\(path)\" is dimmed right now, so it can't be chosen."
        case .unknownKeys(let keys): "\"\(keys)\" isn't a key Omnis knows. Use names like return, tab, escape, space, up, down, cmd+n."
        case .noSuchApp(let name): "There's no app called \"\(name)\" on this Mac."
        case .noApp: "No app is open to act in. Open one first."
        }
    }
}
