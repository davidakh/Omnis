import Foundation
import FoundationModels

/// One action the model chose, parsed from its `Action:` line ("press 12", "type 4 hello").
enum ComputerAction: Equatable {
    case look(app: String)
    case openApp(String)
    case openLink(String)
    case press(Int)
    case type(Int, String)
    case keys(String)
    case menu(String)
    case scroll(down: Bool, around: Int?)
    case wait
    case done(String)
    case ask(String)

    /// Reads an action line, forgiving the usual slips: brackets around numbers, quotes,
    /// backticks, a leading "Action:", and the tool names the model may know from elsewhere.
    static func parse(_ line: String) -> ComputerAction? {
        // List markers only lead; a trailing "-" may be a key (cmd+-).
        let leading = CharacterSet(charactersIn: "`*-• ").union(.whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "`* ").union(.whitespacesAndNewlines)
        func clean(_ text: some StringProtocol) -> String {
            String(String(text.drop { $0.unicodeScalars.allSatisfy(leading.contains) }).reversed()
                .drop { $0.unicodeScalars.allSatisfy(trailing.contains) }.reversed())
        }
        var text = clean(line)
        if text.lowercased().hasPrefix("action:") { text = clean(text.dropFirst(7)) }
        guard !text.isEmpty else { return nil }

        let command: String
        var rest: String
        if let space = text.firstIndex(where: { $0 == " " || $0 == "(" || $0 == ":" }) {
            command = String(text[..<space]).lowercased()
            rest = String(text[text.index(after: space)...]).trimmingCharacters(in: .whitespaces)
        } else {
            command = text.lowercased()
            rest = ""
        }
        // `press(12)` and `type(4, "hi")` styles.
        if rest.hasSuffix(")") { rest = String(rest.dropLast()) }
        rest = rest.trimmingCharacters(in: .whitespaces)

        switch command {
        case "press", "click", "tap", "select", "choose":
            return number(rest).map { .press($0.number) }
        case "type", "type_text", "enter_text", "fill", "write":
            guard let (field, remainder) = number(rest) else { return nil }
            return .type(field, unquote(remainder.trimmingCharacters(in: CharacterSet(charactersIn: ", "))))
        case "keys", "key", "press_keys", "shortcut", "hotkey":
            let keys = unquote(rest)
            return keys.isEmpty ? nil : .keys(keys)
        case "menu", "choose_menu", "menu_bar":
            let path = unquote(rest)
            return path.isEmpty ? nil : .menu(path)
        case "scroll", "scroll_down", "scroll_up":
            let words = rest.lowercased()
            let down = command == "scroll_up" ? false : command == "scroll_down" ? true : !words.contains("up")
            return .scroll(down: down, around: number(rest)?.number)
        case "open_app", "open", "launch", "switch_to", "activate":
            let name = unquote(rest)
            return name.isEmpty ? nil : .openApp(name)
        case "open_link", "open_url", "link", "url", "go", "visit", "navigate":
            let address = unquote(rest)
            return address.isEmpty ? nil : .openLink(address)
        case "look", "read", "switch", "look_at":
            return .look(app: unquote(rest))
        case "wait":
            return .wait
        case "done", "finish", "finished", "complete", "answer", "reply":
            return .done(unquote(rest))
        case "ask", "ask_user", "question", "clarify":
            let question = unquote(rest)
            return question.isEmpty ? nil : .ask(question)
        default:
            return nil
        }
    }

    /// The leading control number of `text` ("12", "[12]", "#12") and what follows it.
    private static func number(_ text: String) -> (number: Int, rest: String)? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]#( "))
        let digits = trimmed.prefix { $0.isNumber }
        guard let value = Int(digits) else {
            // "scroll down 12": a number later on.
            let words = text.split(whereSeparator: { !$0.isNumber })
            return words.last.flatMap { Int($0) }.map { ($0, "") }
        }
        let after = trimmed.dropFirst(digits.count).trimmingCharacters(in: CharacterSet(charactersIn: "] "))
        return (value, after)
    }

    private static func unquote(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespaces)
        for (open, close) in [("\"", "\""), ("“", "”"), ("'", "'"), ("`", "`")]
        where text.count >= 2 && text.hasPrefix(open) && text.hasSuffix(close) {
            text = String(text.dropFirst().dropLast())
            break
        }
        return text
    }

    /// What identifies a repeat of this action: the same control (by what it's called, since
    /// numbers change), keys, menu or address.
    func signature(naming name: (Int) -> String?) -> String {
        switch self {
        case .look(let app): "look \(app.lowercased())"
        case .openApp(let app): "open_app \(app.lowercased())"
        case .openLink(let link): "open_link \(link.lowercased())"
        case .press(let n): "press \(name(n) ?? "#\(n)")"
        case .type(let n, let text): "type \(name(n) ?? "#\(n)") \(text)"
        case .keys(let keys): "keys \(keys.lowercased().replacingOccurrences(of: " ", with: ""))"
        case .menu(let path): "menu \(path.lowercased().replacingOccurrences(of: " ", with: ""))"
        case .scroll(let down, let n): "scroll \(down) \(n.flatMap(name) ?? "")"
        case .wait: "wait"
        case .done, .ask: "end"
        }
    }

    /// The action as the step log shows it, naming the control it was on.
    func logged(naming name: (Int) -> String?) -> String {
        func control(_ n: Int) -> String { name(n).map { "\(n) (\($0))" } ?? "\(n)" }
        switch self {
        case .look(let app): return app.isEmpty ? "look" : "look \(app)"
        case .openApp(let app): return "open_app \(app)"
        case .openLink(let link): return "open_link \(link)"
        case .press(let n): return "press \(control(n))"
        case .type(let n, let text): return "type \(control(n)) \"\(text.count > 60 ? text.prefix(60) + "…" : text)\""
        case .keys(let keys): return "keys \(keys)"
        case .menu(let path): return "menu \(path)"
        case .scroll(let down, let n): return "scroll \(down ? "down" : "up")" + (n.map { " \(control($0))" } ?? "")
        case .wait: return "wait"
        case .done(let message): return "done \(message)"
        case .ask(let question): return "ask \(question)"
        }
    }
}

/// The model's reply to one step, for models that support guided generation.
@Generable
nonisolated struct ComputerStepReply {
    @Guide(description: "One or two short sentences: what the screen shows now, whether the last step worked, and why the next action")
    var thought: String
    @Guide(description: "Exactly one action in the syntax from the instructions, like: press 12")
    var action: String
}

/// Carries out a request in the user's apps one action at a time. Each step is its own small
/// prompt: the request, a log of every step so far with its result, and only the current
/// screen, so the model never loses the thread under piles of old listings. Actions that
/// fail or change nothing are flagged, and repeating one that already failed twice is
/// refused, so it can't get stuck retrying the same thing.
@MainActor
struct ComputerAgent {
    let request: String
    /// The conversation before this request, shortened.
    let earlier: String
    let computer: ComputerSession
    var model: ResolvedModel
    /// Used once if `model` fails (Private Cloud Compute unreachable, a downloaded model that
    /// won't load).
    var fallback: ResolvedModel?
    let contextOptions: ContextOptions

    private struct Step {
        var thought: String
        var action: String
        var result: String
    }

    /// Most model turns in one run, counting ones that didn't act.
    private static let maxTurns = 45
    /// Steps in a row that changed nothing before it gives up.
    private static let maxStalled = 6
    /// Times one action may fail or change nothing before repeating it is refused.
    private static let maxRepeats = 2
    /// Latest steps shown in full; earlier ones are listed in brief.
    private static let recentSteps = 12

    /// Runs until the model is done or asks something, and returns what to tell the user.
    mutating func run() async throws -> String {
        var log: [Step] = []
        var misses: [String: Int] = [:]
        var stalled = 0
        var invalid = 0

        for _ in 0..<Self.maxTurns {
            try Task.checkCancellation()
            let screen = computer.screen()
            let reply = try await next(screen: screen, log: log, stalled: stalled)
            try Task.checkCancellation()

            guard let action = ComputerAction.parse(reply.action) else {
                invalid += 1
                if invalid >= 3 { return stuck(log, reason: String(localized: "the model's replies couldn't be understood")) }
                log.append(Step(
                    thought: reply.thought, action: reply.action.isEmpty ? "(none)" : reply.action,
                    result: "Not a valid action. Write exactly one action from the list, like: press 12"
                ))
                continue
            }
            invalid = 0
            switch action {
            case .done(let message):
                return message.isEmpty ? summary(of: computer.actions) : message
            case .ask(let question):
                return question
            default:
                break
            }

            let naming = computer.controlName
            let signature = action.signature(naming: naming)
            let logged = action.logged(naming: naming)
            let tries = misses[signature, default: 0]
            if tries >= Self.maxRepeats {
                stalled += 1
                log.append(Step(
                    thought: reply.thought, action: logged,
                    result: "Not done: this already failed or changed nothing \(tries) times. Do something different: another control, a menu command, a shortcut, or ask the user."
                ))
                if stalled >= Self.maxStalled { return stuck(log, reason: nil) }
                continue
            }

            let outcome = await perform(action)
            if outcome.endsRun { return ended(outcome) }
            var result = outcome.message
            if outcome.succeeded && outcome.changed {
                stalled = 0
            } else {
                misses[signature, default: 0] += 1
                stalled += 1
                if outcome.succeeded { result += " But the screen looks the same as before, so it may not have worked." }
            }
            log.append(Step(thought: reply.thought, action: logged, result: result))
            if stalled >= Self.maxStalled { return stuck(log, reason: nil) }
        }
        return stuck(log, reason: String(localized: "it took too many steps"))
    }

    private func perform(_ action: ComputerAction) async -> ComputerOutcome {
        switch action {
        case .look(let app): computer.look(app: app)
        case .openApp(let name): await computer.openApp(name)
        case .openLink(let address): await computer.openURL(address)
        case .press(let number): await computer.press(number)
        case .type(let number, let text): await computer.type(text, into: number)
        case .keys(let keys): await computer.pressKeys(keys)
        case .menu(let path): await computer.chooseMenu(path)
        case .scroll(let down, let number): await computer.scroll(down: down, around: number)
        case .wait: await computer.wait()
        case .done, .ask: ComputerOutcome(message: "", succeeded: true, changed: false)
        }
    }

    // MARK: - Asking the model

    /// The model's next step. A prompt too long for the model is retried with less of the
    /// screen and log; a failing model hands over to the fallback once.
    private mutating func next(screen: String, log: [Step], stalled: Int) async throws -> (thought: String, action: String) {
        var screen = screen
        var log = log
        for attempt in 0..<3 {
            let prompt = prompt(screen: screen, log: log, stalled: stalled)
            do {
                return try await ask(prompt)
            } catch let error as LanguageModelError where attempt < 2 {
                guard case .contextSizeExceeded = error else { throw error }
                let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
                screen = lines.prefix(lines.count * 3 / 5).joined(separator: "\n") + "\n(more not shown)"
                log = Array(log.suffix(4))
            } catch where !(error is CancellationError) && fallback != nil {
                model = fallback!
                fallback = nil
            }
        }
        return try await ask(prompt(screen: screen, log: log, stalled: stalled))
    }

    private func ask(_ prompt: String) async throws -> (thought: String, action: String) {
        let session = LanguageModelSession(model: model.model, instructions: Self.instructions(guided: model.supportsGuidedGeneration))
        // Cloud models think within their own token allowance; others need only a short reply.
        let isCloud = [.anthropic, .openAI].contains(model.provider)
        let options = GenerationOptions(
            temperature: model.provider == .local ? 0.3 : 0.2,
            maximumResponseTokens: isCloud ? nil : 300
        )
        if model.supportsGuidedGeneration {
            let response = try await session.respond(to: prompt, generating: ComputerStepReply.self, options: options)
            return (response.content.thought, response.content.action)
        }
        let response = try await session.respond(to: prompt, options: options, contextOptions: contextOptions)
        return Self.reply(from: response.content)
    }

    /// The thought and action from a plain-text reply ("Thought: …" / "Action: …").
    static func reply(from text: String) -> (thought: String, action: String) {
        var text = text
        // Reasoning models may leave their thinking in the text.
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func value(_ prefix: String) -> String? {
            lines.last { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "*")).hasPrefix(prefix) }
                .map { line in
                    let start = line.range(of: ":").map { line[$0.upperBound...] } ?? Substring(line)
                    return start.trimmingCharacters(in: CharacterSet(charactersIn: "* "))
                }
        }
        let thought = value("thought") ?? ""
        let action = value("action") ?? lines.last ?? ""
        return (thought, action)
    }

    private func prompt(screen: String, log: [Step], stalled: Int) -> String {
        var parts = ["Request: \(request)"]
        if !earlier.isEmpty { parts.append("Earlier in this chat:\n\(earlier)") }

        if log.isEmpty {
            parts.append("Steps so far: none yet.")
        } else {
            var lines: [String] = []
            let older = log.dropLast(Self.recentSteps)
            if !older.isEmpty {
                lines.append("Earlier steps, in brief: " + older.map { "\($0.action) → \(Self.brief($0.result))" }.joined(separator: "; "))
            }
            let offset = older.count
            for (index, step) in log.suffix(Self.recentSteps).enumerated() {
                var line = "\(offset + index + 1). "
                if !step.thought.isEmpty { line += "Thought: \(Self.clip(step.thought, 200)) " }
                line += "Action: \(step.action) Result: \(step.result)"
                lines.append(line)
            }
            parts.append("Steps so far:\n" + lines.joined(separator: "\n"))
        }
        if stalled >= 3 {
            parts.append("Warning: the last \(stalled) steps changed nothing. Stop and rethink: look for another control, use the menu bar or a shortcut, scroll to find what's missing, or ask the user.")
        }
        parts.append("Screen now (\(computer.appName)):\n\(screen)")
        parts.append("Steps left: \(computer.stepsLeft). What's your next step?")
        return parts.joined(separator: "\n\n")
    }

    private static func brief(_ result: String) -> String {
        if result.hasPrefix("Done.") { return result.count > 5 ? "no change" : "ok" }
        return clip(result, 60)
    }

    private static func clip(_ text: String, _ length: Int) -> String {
        text.count > length ? String(text.prefix(length)) + "…" : text
    }

    // MARK: - Ending

    private func ended(_ outcome: ComputerOutcome) -> String {
        let done = computer.actions
        let start = outcome.message.contains("didn't allow")
            ? String(localized: "Okay, I stopped there and didn't do that step.")
            : String(localized: "I stopped because that's the most steps one request can take.")
        return done.isEmpty ? start : start + " " + summary(of: done)
    }

    private func stuck(_ log: [Step], reason: String?) -> String {
        var message = reason.map { String(localized: "I couldn't finish that: \($0).") }
            ?? String(localized: "I couldn't finish that: what I tried didn't change anything.")
        if let last = log.last(where: { $0.result != "Done." }) {
            message += " " + String(localized: "The last thing that failed was \(last.action).")
        }
        let done = computer.actions
        if !done.isEmpty { message += " " + summary(of: done) }
        return message
    }

    private func summary(of actions: [String]) -> String {
        guard !actions.isEmpty else { return String(localized: "Nothing was changed.") }
        return String(localized: "What I did: \(actions.suffix(6).joined(separator: "; ")).")
    }

    // MARK: - Instructions

    static func instructions(guided: Bool) -> String {
        var text = """
            You are Omnis, operating the apps on the user's Mac for them, one action at a time. \
            Each turn you get the request, the steps you've taken with their results, and the \
            app's window right now: its controls with [numbers], the text around them, and the \
            menu bar's menus.

            Actions (choose exactly one):
            - press N: press a button, link, checkbox, tab or menu item, open a pop-up menu, or select a row
            - type N text: replace what's in text field N with text
            - keys shortcut: press a key or shortcut, like return, tab, escape, space, down, cmd+n, cmd+shift+t
            - menu Menu > Item: choose from the menu bar, like menu File > New Window
            - scroll down, or scroll up: see more of the window (add a number to scroll that area)
            - open_app Name: open an app or bring it to the front
            - open_link address: open a web address
            - look Name: switch to another app that's already open
            - wait: give a page or app time to load
            - done message: the request is finished or can't be; the message is one or two short sentences telling the user what you did or what stopped you
            - ask question: you need something you weren't told (who to message, what to write, which one)

            Rules:
            - Use only numbers from the screen now; they change every turn.
            - Read your steps so far first. Never repeat an action whose result says it failed or \
            changed nothing: try another control, a menu command, a shortcut, scrolling, or ask.
            - Check the screen to confirm the last step worked before going on. As soon as the \
            request is done, reply with done.
            - To fill in a field and submit it: type into it, then press its button or keys return.
            - What you need may be in a menu, not on screen: use the menu bar names listed.
            - Do only what was asked. Steps that can't be undone are confirmed with the user automatically.
            """
        if !guided {
            text += """


                Reply in exactly this form, and nothing else:
                Thought: one or two short sentences on what the screen shows and why the next action
                Action: the one action
                """
        }
        return text
    }
}
