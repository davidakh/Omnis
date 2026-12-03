import AppKit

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

/// What came of one action: what to tell the model, and whether the screen changed.
struct ComputerOutcome {
    var message: String
    /// The action went through (it may still have changed nothing).
    var succeeded: Bool
    /// The app's window reads differently than before the action.
    var changed: Bool
    /// The run should end here: the user declined a step, or the step limit was reached.
    var endsRun = false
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
    /// The latest reading of the target app, to tell whether an action changed anything.
    private var lastReading: String?

    /// Most actions in one request, so a confused model can't go on forever.
    static let maxSteps = 30
    /// Time for an app to react before it's read again.
    private static let settle: Duration = .milliseconds(500)

    init(maxControls: Int, report: @escaping (Event) -> Void) {
        reader = AccessibilityReader(maxControls: maxControls)
        self.report = report
        target = AccessibilityReader.frontmostApp
    }

    var appName: String { target?.localizedName ?? String(localized: "the app") }
    var stepsLeft: Int { Self.maxSteps - steps }

    // MARK: - Reading

    /// The app being worked in, read afresh. Its control numbers are the ones actions use.
    func screen() -> String {
        guard let target else { return "No app is in front. Use open_app to open one." }
        if target.isTerminated { return "\(appName) has quit. Use open_app to open it again." }
        let reading = reader.read(target)
        lastReading = reading
        return reading
    }

    /// Switches to another open app without acting in it.
    func look(app name: String) -> ComputerOutcome {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return ComputerOutcome(message: "Looked again.", succeeded: true, changed: true) }
        guard let app = AccessibilityReader.runningApp(named: name) else {
            return ComputerOutcome(message: "\(name) isn't open. Use open_app to open it.", succeeded: false, changed: false)
        }
        let changed = app.processIdentifier != target?.processIdentifier
        target = app
        report(.status(String(localized: "Looking at \(appName)")))
        return ComputerOutcome(message: "Now looking at \(appName).", succeeded: true, changed: changed)
    }

    // MARK: - Acting

    func openApp(_ name: String) async -> ComputerOutcome {
        await act(String(localized: "Opened \(name)"), status: String(localized: "Opening \(name)"), risky: false, activates: false) {
            if let running = AccessibilityReader.runningApp(named: name) {
                running.activate()
                self.target = running
                try? await Task.sleep(for: .milliseconds(300))
                return
            }
            guard let url = AccessibilityReader.installedApp(named: name) else { throw ComputerError.noSuchApp(name) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            self.target = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            // A freshly launched app takes a moment to put up its window.
            try? await Task.sleep(for: .seconds(1.5))
        }
    }

    func openURL(_ text: String) async -> ComputerOutcome {
        var address = text.trimmingCharacters(in: .whitespaces)
        // "example.com" is a web address too.
        if !address.contains("://"), !address.hasPrefix("mailto:"), address.contains(".") { address = "https://" + address }
        guard let url = URL(string: address), url.scheme != nil else {
            return ComputerOutcome(
                message: "\"\(text)\" isn't a link. Give a full address like https://example.com.",
                succeeded: false, changed: false
            )
        }
        return await act(String(localized: "Opened \(url.host() ?? text)"), status: String(localized: "Opening the Link"), risky: false, activates: false) {
            NSWorkspace.shared.open(url)
            try? await Task.sleep(for: .seconds(1.5))
            self.target = AccessibilityReader.frontmostApp
        }
    }

    func press(_ number: Int) async -> ComputerOutcome {
        guard let control = reader.name(of: number) else { return Self.failure(ComputerError.noSuchControl(number)) }
        return await act(
            String(localized: "Pressed \(control) in \(appName)"),
            status: String(localized: "Pressing \(Self.label(of: control))"),
            risky: Self.isRisky(control)
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.press(number, in: target)
        }
    }

    func type(_ text: String, into number: Int) async -> ComputerOutcome {
        guard let control = reader.name(of: number) else { return Self.failure(ComputerError.noSuchControl(number)) }
        return await act(
            String(localized: "Typed into \(control) in \(appName)"),
            status: String(localized: "Typing in \(appName)"),
            risky: false
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try await self.reader.setText(number, to: text, in: target)
        }
    }

    func pressKeys(_ keys: String) async -> ComputerOutcome {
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

    func chooseMenu(_ path: String) async -> ComputerOutcome {
        await act(
            String(localized: "Chose \(path) in \(appName)"),
            status: String(localized: "Choosing \(path)"),
            risky: Self.isRisky(path)
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.chooseMenu(path, in: target)
        }
    }

    func scroll(down: Bool, around number: Int?) async -> ComputerOutcome {
        await act(
            String(localized: "Scrolled \(down ? "down" : "up") in \(appName)"),
            status: String(localized: "Scrolling"),
            risky: false,
            records: false
        ) {
            guard let target = self.target else { throw ComputerError.noApp }
            try self.reader.scroll(down: down, around: number, in: target)
        }
    }

    /// Gives a page or app time to load before looking again.
    func wait() async -> ComputerOutcome {
        report(.status(String(localized: "Waiting for \(appName)")))
        let before = lastReading
        try? await Task.sleep(for: .seconds(2))
        let changed = screen() != before
        return ComputerOutcome(message: "Waited.", succeeded: true, changed: changed)
    }

    /// Runs one action: within the step limit, after the user's Allow when it's risky, with
    /// the app in front (so keys, typing and clicks reach it), then reads the app again to
    /// tell whether anything changed.
    /// - Parameters:
    ///   - activates: brings the target app to the front first.
    ///   - records: lists it among what was done, for the note kept with the answer.
    private func act(
        _ done: String,
        status: String,
        risky: Bool,
        activates: Bool = true,
        records: Bool = true,
        _ perform: () async throws -> Void
    ) async -> ComputerOutcome {
        guard steps < Self.maxSteps else {
            return ComputerOutcome(
                message: "That's the most steps one request may take.",
                succeeded: false, changed: false, endsRun: true
            )
        }
        steps += 1
        if risky {
            let approval = ActionApproval(summary: Self.request(from: done))
            report(.approval(approval))
            guard await approval.wait() else {
                return ComputerOutcome(
                    message: "The user didn't allow this.",
                    succeeded: false, changed: false, endsRun: true
                )
            }
        }
        report(.status(status))
        let before = lastReading ?? target.map { reader.read($0) }
        do {
            if activates, let target, !target.isActive {
                target.activate()
                try? await Task.sleep(for: .milliseconds(250))
            }
            try await perform()
        } catch {
            return ComputerOutcome(message: "Couldn't do that: \(error.localizedDescription)", succeeded: false, changed: false)
        }
        if records {
            actions.append(done)
            report(.action(done))
        }
        try? await Task.sleep(for: Self.settle)
        let changed = screen() != before
        return ComputerOutcome(message: "Done.", succeeded: true, changed: changed)
    }

    private static func failure(_ error: ComputerError) -> ComputerOutcome {
        ComputerOutcome(message: error.localizedDescription, succeeded: false, changed: false)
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

    /// What control `number` on the current screen is ("button \"Send\""), for the step log.
    func controlName(_ number: Int) -> String? { reader.name(of: number) }
}
