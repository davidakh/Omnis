import Foundation
import FoundationModels

/// The early part of a long conversation, condensed, so answers still know what was said
/// after those turns stop being sent word for word.
struct ConversationMemory: Equatable {
    var summary = ""
    /// How many of the thread's first turns the summary covers. Later turns are sent as they are.
    var coveredTurns = 0
}

/// Decides which earlier turns an answer carries word for word, and folds the rest into a
/// running summary. Summaries are written after an answer, in the background, never while
/// someone waits for one; turns not summarized yet still reach the answer, shortened.
struct ConversationSummarizer {
    let resolver: ModelResolver

    /// Share of the answer budget the turns sent word for word may use.
    private static let historyShare = 0.35
    /// Share for turns that fell out of that window but aren't summarized yet.
    private static let digestShare = 0.10
    /// How many such turns pile up before they're summarized, so it isn't after every answer.
    private static let batch = 3
    /// How much of each earlier answer a downloaded model keeps.
    static let localAnswerLength = 700

    /// The turns the summary doesn't cover, split into the latest ones that fit the history
    /// budget (always at least the last) and the older ones before them.
    static func window(_ pending: [AskTurn], model: ResolvedModel) -> (older: [AskTurn], recent: [AskTurn]) {
        let budget = Double(model.answerBudget) * historyShare
        var used = 0.0
        var count = 0
        for turn in pending.reversed() {
            let tokens = Double(tokens(of: turn, model: model))
            if count > 0, used + tokens > budget { break }
            used += tokens
            count += 1
        }
        return (Array(pending.dropLast(count)), Array(pending.suffix(count)))
    }

    /// Tokens a turn takes when sent word for word.
    static func tokens(of turn: AskTurn, model: ResolvedModel) -> Int {
        let answer = model.provider == .local ? String(turn.answer.prefix(localAnswerLength)) : turn.answer
        return model.estimatedTokens(turn.question) + model.estimatedTokens(answer) + model.estimatedTokens(turn.note)
    }

    /// Turns outside the window, cut to their opening lines, for an answer that comes before
    /// their summary does. Empty when there are none.
    static func digest(_ older: [AskTurn], model: ResolvedModel) -> String {
        guard !older.isEmpty else { return "" }
        let characters = Int(Double(model.answerBudget) * digestShare * model.charactersPerToken)
        let perTurn = max(160, characters / older.count)
        return older.suffix(max(1, characters / 160)).map { turn in
            let line = "User: \(turn.question)\nOmnis: \(turn.answer)"
            return line.count > perTurn ? String(line.prefix(perTurn)) + "…" : line
        }
        .joined(separator: "\n")
    }

    /// The memory with every turn outside the window folded into its summary, once enough
    /// have piled up; nil when it's not time yet, or no model could write one (they're tried
    /// again after the next answer).
    func refresh(_ history: [AskTurn], memory: ConversationMemory, model: ResolvedModel) async -> ConversationMemory? {
        let pending = Array(history.dropFirst(memory.coveredTurns))
        let older = Self.window(pending, model: model).older
        guard older.count >= Self.batch else { return nil }
        // A downloaded model's GPU is left free for the next question; Apple's on-device
        // model runs on the Neural Engine.
        let writer = model.provider == .local ? (try? resolver.onDevice()) ?? model : model
        var summary = try? await summarize(older, after: memory.summary, model: writer)
        if summary == nil, !writer.isOnDevice, let onDevice = try? resolver.onDevice() {
            summary = try? await summarize(older, after: memory.summary, model: onDevice)
        }
        guard let summary, !summary.isEmpty else { return nil }
        return ConversationMemory(summary: summary, coveredTurns: memory.coveredTurns + older.count)
    }

    private func summarize(_ turns: [AskTurn], after previous: String, model: ResolvedModel) async throws -> String {
        // About a tenth of what an answer reads, within reason.
        let targetTokens = min(700, max(250, model.answerBudget / 10))
        let words = targetTokens * 3 / 4

        // Summaries aren't answers: they get the model's whole budget. Each turn gets an even
        // share of what's left after the instructions, the earlier summary and the summary itself.
        let available = Int(Double(model.promptBudget - targetTokens - 400) * model.charactersPerToken) - previous.count
        let perTurn = max(400, available / max(1, turns.count))
        let transcript = turns.map { turn in
            var entry = "User: \(turn.question.prefix(perTurn / 4))"
            if !turn.note.isEmpty { entry += "\n(Based on: \(turn.note.prefix(perTurn / 4)))" }
            let answer = turn.answer.prefix(max(200, perTurn - entry.count))
            return entry + "\nOmnis: \(answer)\(answer.count < turn.answer.count ? "…" : "")"
        }
        .joined(separator: "\n\n")

        let session = LanguageModelSession(model: model.model, instructions: """
            You keep the memory of a conversation between a user and Omnis, their assistant. \
            Write one summary that lets Omnis continue the conversation without the original \
            messages: what the user asked and wants, facts, names, numbers, dates, decisions and \
            preferences they gave, what was on their screen or in their files, what Omnis \
            answered or recommended, and anything left open. Keep every specific; drop \
            pleasantries. Plain prose or a short list, at most \(words) words.
            """)
        var prompt = ""
        if !previous.isEmpty {
            prompt += "Summary so far:\n\(previous)\n\nLater messages:\n"
        }
        prompt += transcript + "\n\nWrite the updated summary of the whole conversation."
        let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: targetTokens * 3 / 2)
        let response = try await session.respond(to: prompt, options: options)
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
