import Foundation
import FoundationModels

/// What a question needs beyond the conversation itself.
struct ContextNeeds {
    var screen = false
    /// What to search the web for; nil when no search is needed.
    var searchQuery: String?
    /// Links in the question, read directly.
    var links: [URL] = []
    /// The user wants Omnis to do something in their apps, not just answer (computer use).
    var action = false

    var usesWeb: Bool { searchQuery != nil || !links.isEmpty }
}

@Generable
struct ContextChoice {
    @Guide(description: "true if the user wants Omnis to do something on their Mac for them, in an app: open or use an app, click, type, send, create, change a setting. false if they only want an answer, text or advice")
    var needsAction: Bool
    @Guide(description: "true if the answer is in something open on the user's screen right now (document, email, web page, code, error, form)")
    var needsScreen: Bool
    @Guide(description: "true if the answer needs current or specific facts from the internet: news, prices, weather, scores, schedules, recent releases, or details about a particular product, place, company or person")
    var needsWeb: Bool
    @Guide(description: "A short search engine query for those facts when needsWeb is true, otherwise empty")
    var searchQuery: String
}

/// Decides whether a question needs the screen and the web, so each is only used (and the
/// screen permission only asked for) when it matters. Wording settles the obvious cases; one
/// quick call to the on-device model decides the rest, for both at once.
struct ContextPlanner {
    let resolver: ModelResolver

    /// - Parameters:
    ///   - previous: the thread's last question and what its answer used, so follow-ups like
    ///     "and tomorrow?" keep looking at the same thing.
    ///   - allowsActions: whether it may be computer use (Accessibility is granted, or can be).
    func plan(_ question: String, previous: AskTurn?, allowsScreen: Bool, allowsWeb: Bool, allowsActions: Bool = true) async -> ContextNeeds {
        var needs = ContextNeeds()
        // Plainly a request to do something: that's all it needs.
        if allowsActions, Self.asksToAct(question) {
            needs.action = true
            return needs
        }
        let screenUnsure = allowsScreen && ScreenRelevance.quickDecision(for: question) == .unsure
        needs.screen = allowsScreen && !screenUnsure

        var webUnsure = false
        if allowsWeb {
            needs.links = Self.links(in: question)
            if Self.asksForWeb(question) {
                needs.searchQuery = Self.query(from: question)
            } else {
                // A pasted link is the page to read; searching as well rarely adds anything.
                webUnsure = needs.links.isEmpty
            }
        }

        guard screenUnsure || webUnsure, let choice = await ask(question, previous: previous) else { return needs }
        if allowsActions, choice.needsAction {
            return ContextNeeds(action: true)
        }
        if screenUnsure { needs.screen = choice.needsScreen }
        if webUnsure, choice.needsWeb {
            let query = choice.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            needs.searchQuery = query.isEmpty ? Self.query(from: question) : String(query.prefix(200))
        }
        return needs
    }

    // MARK: - Wording

    /// Requests that start by telling Omnis to do something in an app ("Open Notes…",
    /// "Send Anna…", "Turn on dark mode"). Narrow on purpose: "change this sentence" or
    /// "create a plan" want an answer, and the model decides anything less plain.
    private static let actionWords = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:hey )?omnis,?\s+)?(?:please\s+|can you\s+|could you\s+|would you\s+)?(?:open|launch|quit|click|press|tap|send|reply to|forward|mute|unmute|play|pause|archive|turn (?:on|off)|switch (?:on|off)|enable|disable|go to|navigate to|fill (?:in|out)|type|set (?:an?|my|the) (?:timer|alarm|reminder|wallpaper|volume|brightness)|create (?:an? )?(?:new )?(?:note|event|reminder|folder|file|document|tab|window|playlist|email|message)|new (?:note|tab|window|email|message|event|reminder)|close (?:the |this |that |all )?(?:tab|window|app))\b"#,
        options: [.caseInsensitive]
    )

    private static func asksToAct(_ question: String) -> Bool {
        actionWords?.firstMatch(in: question, range: NSRange(question.startIndex..., in: question)) != nil
    }

    /// Words that ask for something current or for a search. Matched as whole words.
    private static let webWords = try? NSRegularExpression(
        pattern: #"\b(search|look up|look it up|google|on the web|online|internet|latest|newest|news|headlines|today|tonight|tomorrow|yesterday|this week|this weekend|this month|this year|right now|currently|recent|recently|price|prices|stock|weather|forecast|score|scores|who won|release date|come out|came out|open now|near me|20[2-9][0-9])\b"#,
        options: [.caseInsensitive]
    )

    private static func asksForWeb(_ question: String) -> Bool {
        webWords?.firstMatch(in: question, range: NSRange(question.startIndex..., in: question)) != nil
    }

    /// Leading requests that aren't part of what to search for.
    private static let requestPrefixes = [
        "search the web for", "search online for", "search for", "search", "look up", "google",
        "can you", "could you", "please"
    ]

    /// The question as a search query, without "search for…" and the like.
    private static func query(from question: String) -> String {
        var query = question.trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = true
        while stripped {
            stripped = false
            for prefix in requestPrefixes where query.lowercased().hasPrefix(prefix + " ") {
                query = String(query.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
            }
        }
        return String(query.prefix(200))
    }

    private static func links(in question: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        return detector
            .matches(in: question, range: NSRange(question.startIndex..., in: question))
            .compactMap(\.url)
            .filter { ["http", "https"].contains($0.scheme?.lowercased()) }
    }

    // MARK: - Model

    private func ask(_ question: String, previous: AskTurn?) async -> ContextChoice? {
        // Apple's on-device model first: it's fast at a quick choice, and it leaves a downloaded
        // model's GPU free to load and answer instead of reading this prompt first.
        var resolved = try? resolver.onDevice()
        if resolved == nil { resolved = await resolver.preferred(needsGuidedGeneration: true) }
        guard let model = resolved?.model else { return nil }
        let today = Date.now.formatted(date: .long, time: .omitted)
        let session = LanguageModelSession(model: model, instructions: """
            Decide what the user's message needs. Today is \(today). Examples:
            "What does this function do?" -> screen
            "Can you help me reply?" -> screen
            "Who won the Lakers game?" -> web, query "Lakers game result"
            "What's the weather in Lisbon this weekend?" -> web, query "Lisbon weather this weekend"
            "Is the new MacBook Pro worth it?" -> web, query "new MacBook Pro review"
            "What's the capital of Portugal?" -> neither
            "Give me ideas for a team offsite" -> neither
            "Let Anna know I'm running late" -> action
            "Put this week's dentist appointment in my calendar" -> action
            "Help me word a reply to Anna" -> screen
            """)
        var prompt = "Message: \(question)"
        if let previous {
            let source = previous.usedWeb ? "the web" : previous.usedScreen ? "the screen" : "general knowledge"
            prompt = "Previous message (answered from \(source)): \(previous.question)\n" + prompt
        }
        let options = GenerationOptions(samplingMode: .greedy)
        return try? await session.respond(to: prompt, generating: ContextChoice.self, options: options).content
    }
}
