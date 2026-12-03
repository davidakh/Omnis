import AppKit
import FoundationModels

/// A step that can't be undone (sending, deleting, buying…), waiting for the user's Allow.
@MainActor
@Observable
final class ActionApproval: Identifiable {
    let id = UUID()
    /// What's about to happen ("Press “Send” in Messages").
    let summary: String
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?

    init(summary: String) {
        self.summary = summary
    }

    func resolve(_ allowed: Bool) {
        continuation?.resume(returning: allowed)
        continuation = nil
    }

    /// Waits for the user's choice; declined if the answer is stopped first.
    func wait() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                if Task.isCancelled { resolve(false) }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(false) }
        }
    }
}

/// One run of computer use: which app it's working in, what it's done, and the controls it
/// last read. Every action goes through here, so risky ones are always confirmed first.
@MainActor
final class ComputerSession {
    enum Event {
        /// What it's doing right now ("Pressing Send").
        case status(String)
        /// A step it took ("Pressed “Send” in Messages").
        case action(String)
        /// A step that needs the user's Allow first.
        case approval(ActionApproval)
    }

    private let reader: AccessibilityReader
    private let report: (Event) -> Void
    private var target: NSRunningApplication?
    private(set) var actions: [String] = []
    private var steps = 0

    /// Most actions in one request, so a confused model can't go on forever.
    private static let maxSteps = 30
    /// Time for an app to react before it's read again.
    private static let settle: Duration = .milliseconds(450)

    init(maxControls: Int, report: @escaping (Event) -> Void) {
        reader = AccessibilityReader(maxControls: maxControls)
        self.report = report
        target = AccessibilityReader.frontmostApp
    }

    private var appName: String { target?.localizedName ?? String(localized: "the app") }

    // MARK: - Reading

    func look(app name: String) -> String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let app = AccessibilityReader.runningApp(named: name) else {
                return "\(name) isn't open. Use open_app to open it."
            }
            target = app
        }
        guard let target else { return ComputerError.noApp.localizedDescription }
        report(.status(String(localized: "Looking at \(appName)")))
        return reader.read(target)
    }

    // MARK: - Acting

    func openApp(_ name: String) async -> String {
        await act(String(localized: "Opened \(name)"), status: String(localized: "Opening \(name)"), risky: false) {
            if let running = AccessibilityReader.runningApp(named: name) {
                running.activate()
                self.target = running
                return
            }
            guard let url = AccessibilityReader.installedApp(named: name) else { throw ComputerError.noSuchApp(name) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            self.target = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            // A freshly launched app takes a moment to put up its window.
            try? await Task.sleep(for: .seconds(1.2))
        }
    }

    func openURL(_ text: String) async -> String {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)), url.scheme != nil else {
            return "\"\(text)\" isn't a link. Give a full address like https://example.com."
        }
        return await act(String(localized: "Opened \(url.host() ?? text)"), status: String(localized: "Opening the Link"), risky: false) {
            NSWorkspace.shared.open(url)
            try? await Task.sleep(for: .seconds(1))
            self.target = AccessibilityReader.frontmostApp
        }
    }

    func press(_ number: Int) async -> String {
        guard let control = reader.name(of: number) else { return ComputerError.noSuchControl(number).localizedDescription }
        return await act(
            String(localized: "Pressed \(control) in \(appName)"),
            status: String(localized: "Pressing \(Self.label(of: control))"),
            risky: Self.isRisky(control)
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.press(number, in: target)
        }
    }

    func type(_ text: String, into number: Int) async -> String {
        guard let control = reader.name(of: number) else { return ComputerError.noSuchControl(number).localizedDescription }
        return await act(
            String(localized: "Typed into \(control) in \(appName)"),
            status: String(localized: "Typing in \(appName)"),
            risky: false
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.setText(number, to: text, in: target)
        }
    }

    func pressKeys(_ keys: String) async -> String {
        // Return and Enter send messages and submit forms, so they're confirmed like a Send
        // button, as are the shortcuts that delete or quit.
        let risky = ["return", "enter", "cmd+delete", "cmd+backspace", "cmd+q", "cmd+shift+delete"]
            .contains { keys.lowercased().replacingOccurrences(of: " ", with: "").hasSuffix($0) }
        return await act(
            String(localized: "Pressed \(keys) in \(appName)"),
            status: String(localized: "Pressing \(keys)"),
            risky: risky
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try AccessibilityReader.pressKeys(keys, to: target)
        }
    }

    func chooseMenu(_ path: String) async -> String {
        await act(
            String(localized: "Chose \(path) in \(appName)"),
            status: String(localized: "Choosing \(path)"),
            risky: Self.isRisky(path)
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.chooseMenu(path, in: target)
        }
    }

    /// Runs one action: within the step limit, after the user's Allow when it's risky, then
    /// reads the app again so the model sees what changed.
    private func act(_ done: String, status: String, risky: Bool, _ perform: () async throws -> Void) async -> String {
        guard steps < Self.maxSteps else {
            return "That's the most steps one request may take. Stop and tell the user what's left to do."
        }
        steps += 1
        if risky {
            let approval = ActionApproval(summary: Self.request(from: done))
            report(.approval(approval))
            guard await approval.wait() else {
                return "The user didn't allow this. Don't try it another way; stop and tell them it wasn't done."
            }
        }
        report(.status(status))
        do {
            try await perform()
        } catch {
            return "Couldn't do that: \(error.localizedDescription)"
        }
        actions.append(done)
        report(.action(done))
        try? await Task.sleep(for: Self.settle)
        guard let target else { return "Done." }
        return "Done.\n\nNow:\n" + reader.read(target)
    }

    // MARK: - Risk

    /// Words on controls whose effect can't be taken back.
    private static let riskyWords = try? NSRegularExpression(
        pattern: #"\b(send|delete|remove|erase|trash|discard|don'?t save|buy|purchase|pay|order|checkout|check out|submit|post|publish|share|transfer|subscribe|unsubscribe|confirm|accept|decline|call|sign out|log ?out|quit|shut ?down|restart|empty|overwrite|replace|uninstall|format|reset)\b"#,
        options: [.caseInsensitive]
    )

    private static func isRisky(_ text: String) -> Bool {
        riskyWords?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// "Pressed button “Send” in Messages" as a request: "Press button “Send” in Messages".
    private static func request(from done: String) -> String {
        for (past, present) in [("Pressed ", "Press "), ("Chose ", "Choose ")] where done.hasPrefix(past) {
            return present + done.dropFirst(past.count)
        }
        return done
    }

    /// The quoted part of a control's name ("Send" from `button "Send"`), or the name itself.
    private static func label(of control: String) -> String {
        guard let start = control.firstIndex(of: "\""), let end = control.lastIndex(of: "\""), start < end else {
            return control
        }
        return String(control[control.index(after: start)..<end])
    }
}

// MARK: - Tools

nonisolated struct LookTool: Tool {
    let session: ComputerSession
    let name = "look"
    let description = "Lists the controls in an app's front window, each with a [number], and the text around them. Look before acting when unsure what's on screen."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The app to look at, by name, or empty for the app being worked in")
        var app: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.look(app: arguments.app)
    }
}

nonisolated struct OpenAppTool: Tool {
    let session: ComputerSession
    let name = "open_app"
    let description = "Opens an app by name (like Messages, Safari, Notes) or brings it to the front if it's open, and works in it from then on."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The app's name")
        var name: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.openApp(arguments.name)
    }
}

nonisolated struct OpenLinkTool: Tool {
    let session: ComputerSession
    let name = "open_link"
    let description = "Opens a web address in the browser, or another kind of link in its app."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The full address, like https://example.com")
        var url: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.openURL(arguments.url)
    }
}

nonisolated struct PressTool: Tool {
    let session: ComputerSession
    let name = "press"
    let description = "Presses a button, checkbox, tab, link or menu item, opens a pop-up menu, or selects a row, by its [number] from the latest look."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The control's number from the latest look")
        var control: Int
    }

    func call(arguments: Arguments) async throws -> String {
        await session.press(arguments.control)
    }
}

nonisolated struct TypeTool: Tool {
    let session: ComputerSession
    let name = "type_text"
    let description = "Puts text into a text field or text area by its [number] from the latest look, replacing what's in it."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The field's number from the latest look")
        var control: Int
        @Guide(description: "The text to put in it")
        var text: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.type(arguments.text, into: arguments.control)
    }
}

nonisolated struct KeysTool: Tool {
    let session: ComputerSession
    let name = "press_keys"
    let description = "Presses a key or keyboard shortcut in the app, like return, tab, escape, down, cmd+n or cmd+shift+t."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "The key or shortcut, with modifiers joined by +")
        var keys: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.pressKeys(arguments.keys)
    }
}

nonisolated struct MenuTool: Tool {
    let session: ComputerSession
    let name = "choose_menu"
    let description = "Chooses an item from the app's menu bar by its path, like \"File > New Window\" or \"Format > Font > Bold\"."

    @Generable
    nonisolated struct Arguments {
        @Guide(description: "Menu names from the menu bar down, joined by >")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        await session.chooseMenu(arguments.path)
    }
}

extension ComputerSession {
    /// Everything the model can do with this session.
    var tools: [any Tool] {
        [
            LookTool(session: self), OpenAppTool(session: self), OpenLinkTool(session: self),
            PressTool(session: self), TypeTool(session: self), KeysTool(session: self), MenuTool(session: self)
        ]
    }
}
