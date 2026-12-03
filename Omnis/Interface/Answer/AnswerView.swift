import SwiftUI

/// A question thread (see `AnswerThread`): the conversation scrolling behind its two toolbars.
struct AnswerView: View {
    @Bindable var state: AppState
    @Bindable var thread: AnswerThread
    /// Shown in the top bar; defaults to the first question.
    var title: String? = nil
    /// The field's placeholder before anything has been asked.
    var emptyPlaceholder = String(localized: "Ask anything")
    /// Shown beside the chats sidebar: the toolbars sit closer to the divider on that side.
    var besideSidebar = false
    let onBack: () -> Void

    @Environment(SurfaceState.self) private var surface: SurfaceState?
    @State private var isRenaming = false
    @State private var thinkingOrb = OrbAnimation(epoch: .now, epochPhase: 0)
    @State private var voice = VoiceInput()
    @FocusState private var fieldFocused: Bool

    private static var size: CGSize { CGSize(width: 340, height: 400) }
    private static var topClear: CGFloat { 60 }      // the thread starts just under the top bar …
    private static var bottomClear: CGFloat { 64 }   // … and ends just above the bottom bar
    private static var font: Font { .system(size: 15) }
    private static var lineHeight: AttributedString.LineHeight { .exact(points: 21) }
    private static var bubbleRadius: CGFloat { 20 }

    private var turns: [AnswerThread.Turn] { thread.turns }
    private var isAnswering: Bool { thread.isAnswering }

    var body: some View {
        ZStack {
            conversation
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar.frame(minHeight: 32, alignment: .bottom)
            }
            .padding(20)
            // Beside the sidebar the back button and the field sit 8 pt from the divider.
            .padding(.leading, besideSidebar ? -12 : 0)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // Ready for a follow-up whenever nothing is streaming: on opening empty, on returning
        // from the compact bar, and each time an answer settles.
        .onAppear {
            if !isAnswering { focusField() }
        }
        .onChange(of: thread.finishedCount) { focusField() }
        .onDisappear { Task { await voice.stop() } }
    }

    // MARK: Bars

    private var topBar: some View {
        ZStack {
            EditableTitle(title: title ?? thread.displayTitle, isEditing: $isRenaming) { name in
                if let id = thread.chatID { state.rename(id, to: name) }
            }
            .toolbarTitleShadow()
            .padding(.horizontal, 44)  // clear of the buttons
            HStack {
                SurfaceButton("chevron.left") { onBack() }
                Spacer()
                ChatMoreMenu(state: state, thread: thread, isRenaming: $isRenaming, onLeave: onBack)
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            // What's attached to the follow-up, above the field.
            if !isAnswering, !thread.tray.isEmpty || thread.tray.problem != nil {
                AttachmentChips(tray: thread.tray)
                    .transition(.blurReplace)
            }
            bottomRow
        }
        .animation(SurfaceMotion.content, value: thread.tray.isEmpty)
    }

    @ViewBuilder
    private var bottomRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isAnswering {
                SurfaceShareButton(item: thread.shareText, subject: thread.displayTitle)
                    .transition(.blurReplace)
                Spacer(minLength: 0)
                SurfaceOrb(animation: thinkingOrb, diameter: 52)
                    .glassEffect(.clear, in: Circle())
                    .frame(height: 32)  // overflows the 32 pt bar, centered on it
                    .transition(.blurReplace)
                Spacer(minLength: 0)
                SurfaceButton("stop.fill", style: .prominent) { thread.stop() }
                    .transition(.blurReplace)
            } else {
                SurfaceButton("plus") { thread.tray.pick() }
                    .help(String(localized: "Attach Images or Files"))
                    .transition(.blurReplace)
                // Fills the bar and grows upward with its text, from a capsule into a rounded rect.
                TextField("", text: $thread.draft, prompt: Text(placeholder), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .foregroundStyle(.white)
                    .lineLimit(1...5)
                    .focused($fieldFocused)
                    .onSubmit(sendFollowUp)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .transition(.blurReplace)
                if showsMic {
                    SurfaceButton(voice.isActive ? "mic.fill" : "mic", style: voice.isActive ? .prominent : .standard) {
                        toggleVoice()
                    }
                    .transition(.blurReplace)
                } else {
                    SurfaceButton("arrow.up", style: .prominent) { sendFollowUp() }
                        .transition(.blurReplace)
                }
            }
        }
        .animation(SurfaceMotion.content, value: isAnswering)
        .animation(SurfaceMotion.content, value: showsMic)
    }

    /// With nothing to send, the send button is a mic; it stays one while dictating, to stop.
    private var showsMic: Bool {
        voice.isActive
            || (thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && thread.tray.items.isEmpty)
    }

    private var placeholder: String {
        if let failure = voice.failure { return failure }
        switch voice.phase {
        case .idle: return turns.isEmpty ? emptyPlaceholder : String(localized: "Ask Followup Question")
        case .preparing: return String(localized: "Getting ready…")
        case .listening: return String(localized: "Listening…")
        }
    }

    // MARK: Conversation

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(turns) { turn in
                        turnView(turn)
                            .id(turn.id)
                            // The newest turn fills the view, so its question can scroll to the top.
                            .frame(
                                minHeight: turn.id == turns.last?.id
                                    ? Self.size.height - Self.topClear - Self.bottomClear
                                    : nil,
                                alignment: .top
                            )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, Self.topClear)
                .padding(.bottom, Self.bottomClear)
            }
            .scrollIndicators(.hidden)
            // Returning from the compact bar starts at the latest exchange.
            .onAppear {
                if turns.count > 1, let last = turns.last { proxy.scrollTo(last.id, anchor: .top) }
            }
            .onChange(of: turns.count) {
                guard let last = turns.last else { return }
                withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(last.id, anchor: .top) }
            }
        }
        .mask {
            // A strong fade: text all but disappears behind the toolbars, then eases in just
            // past them.
            let (h, top, bottom) = (Self.size.height, Self.topClear, Self.bottomClear)
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.08), location: top * 0.45 / h),
                    .init(color: .black.opacity(0.45), location: top * 0.85 / h),
                    .init(color: .black, location: (top + 12) / h),
                    .init(color: .black, location: (h - bottom - 16) / h),
                    .init(color: .black.opacity(0.45), location: (h - bottom * 0.85) / h),
                    .init(color: .black.opacity(0.08), location: (h - bottom * 0.45) / h),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
        .surfaceScrollable()
    }

    private func turnView(_ turn: AnswerThread.Turn) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // What was attached, above the question it went with.
            if !turn.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(turn.attachments) { AttachmentChip(attachment: $0) }
                    }
                }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
                .padding(.bottom, -6)
            }

            Text(turn.question)
                .font(Self.font)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)

            // What Omnis said it's doing, kept above the answer once it arrives.
            if let preface = turn.preface {
                StreamingText(AttributedString(preface), revealsInitialText: turn.isStreaming)
                    .font(Self.font)
                    .environment(\.lineHeight, Self.lineHeight)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.blurReplace)
            }

            // Then what happened before the answer ("Thought for 10 Seconds", "Read the
            // Contents of Messages"), once the answer has begun.
            if !turn.answer.isEmpty, let step = turn.step {
                Text(step)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .transition(.blurReplace)
            }

            // The steps computer use took, as it takes them.
            if !turn.actions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(turn.actions.enumerated()), id: \.offset) { _, action in
                        Label(action, systemImage: "checkmark.circle.fill")
                            .labelStyle(.titleOnly)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.4))
                            .fixedSize(horizontal: false, vertical: true)
                            .transition(.blurReplace)
                    }
                }
            }

            // A step that can't be undone, waiting for the user.
            if let approval = turn.approval {
                ApprovalCard(approval: approval) { allowed in
                    thread.resolve(approval, allowed: allowed)
                }
                .transition(.blurReplace)
            }

            if turn.answer.isEmpty && turn.isStreaming {
                HStack(spacing: 8) {
                    ShimmerText(turn.status)
                    ProgressPercent(percent: turn.progress)
                }
                .font(Self.font)
                .transition(.blurReplace)
            } else {
                StreamingText(Self.formatted(turn.answer), revealsInitialText: turn.isStreaming)
                    .font(Self.font)
                    .environment(\.lineHeight, Self.lineHeight)
                    .foregroundStyle(.white.opacity(turn.failed ? 0.6 : 1))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let notice = turn.screenNotice {
                ScreenNotice(reason: notice)
                    .transition(.opacity)
            }

            if turn.needsAccessibility {
                AccessibilityNotice()
                    .transition(.opacity)
            }

            if turn.webSources.isEmpty, let notice = turn.webNotice {
                Label(notice, systemImage: "globe")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }

            // Only under the latest answer, once it has finished: feedback and where web facts
            // came from, then the stats.
            if turn.id == turns.last?.id, !turn.isStreaming {
                HStack(spacing: 8) {
                    FeedbackButton(question: turn.question, answer: turn.answer)
                    if !turn.webSources.isEmpty {
                        WebSources(sources: turn.webSources)
                    }
                    Spacer(minLength: 0)
                    // How long it took and how fast it was written: "30s - 15tk/s".
                    if let stats = Self.stats(for: turn) {
                        Text(stats)
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                .transition(.opacity)
            } else if !turn.webSources.isEmpty, !turn.isStreaming {
                // Earlier answers keep their sources.
                WebSources(sources: turn.webSources)
                    .transition(.opacity)
            }
        }
    }

    /// "30s - 15tk/s", or just the time when the model doesn't report tokens.
    private static func stats(for turn: AnswerThread.Turn) -> String? {
        guard let duration = turn.duration, !turn.failed else { return nil }
        let seconds = Int(duration.rounded())
        let time = seconds < 60 ? "\(max(seconds, 1))s" : "\(seconds / 60)m \(seconds % 60)s"
        guard let speed = turn.tokensPerSecond else { return time }
        return "\(time) - \(Int(speed.rounded()))tk/s"
    }

    /// Lists, headings, code and math as well as inline Markdown (see `AnswerFormatting`).
    private static func formatted(_ answer: String) -> AttributedString {
        AnswerFormatting.attributed(answer, size: 15)
    }

    // MARK: Asking

    private func focusField() {
        surface?.makeKey?()
        fieldFocused = true
    }

    /// Sends the follow-up with what's attached; attachments alone are enough to ask about.
    /// Waits for files still being read, so none are left behind.
    private func sendFollowUp() {
        // Sending mid-dictation (Return) waits for the last words before asking.
        if voice.isActive {
            Task {
                await voice.stop()
                sendFollowUp()
            }
            return
        }
        let text = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAttachments = !thread.tray.items.isEmpty
        guard !text.isEmpty || hasAttachments, !thread.tray.isLoading, !isAnswering else { return }
        thread.draft = ""
        thread.ask(text.isEmpty ? AttachmentTray.defaultQuestion : text, attachments: thread.tray.take())
    }

    /// Starts dictating into the field, after whatever is already typed, or stops.
    private func toggleVoice() {
        if voice.isActive {
            Task { await voice.stop() }
            return
        }
        let typed = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        voice.start { transcript in
            thread.draft = typed.isEmpty ? transcript : typed + " " + transcript
        }
    }
}

/// 72 pt capsule: back, the thread's title, and stop while an answer streams.
struct AnswerCompactBar: View {
    let state: AppState
    let thread: AnswerThread
    let onBack: () -> Void

    @State private var isRenaming = false

    var body: some View {
        HStack(spacing: 8) {
            SurfaceButton("chevron.left") { onBack() }
            Group {
                if let turn = thread.turns.last, turn.isStreaming, turn.answer.isEmpty {
                    HStack(spacing: 6) {
                        ShimmerText(turn.status)
                            .lineLimit(1)
                        ProgressPercent(percent: turn.progress)
                    }
                    .font(.system(size: 15, weight: .semibold))
                } else {
                    EditableTitle(title: thread.displayTitle, isEditing: $isRenaming) { name in
                        if let id = thread.chatID { state.rename(id, to: name) }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            if thread.isAnswering {
                SurfaceButton("stop.fill", style: .prominent) { thread.stop() }
                    .transition(.blurReplace)
            } else {
                ChatMoreMenu(state: state, thread: thread, isRenaming: $isRenaming, onLeave: onBack)
                    .transition(.blurReplace)
            }
        }
        .animation(SurfaceMotion.content, value: thread.isAnswering)
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(width: 256, height: 72)
    }
}

/// About how far along an answer is ("42%"), beside its status. Hidden until the estimate
/// first moves.
private struct ProgressPercent: View {
    let percent: Int?

    var body: some View {
        if let percent, percent > 0 {
            Text("\(percent)%")
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.35))
                .contentTransition(.numericText(value: Double(percent)))
                .animation(.smooth(duration: 0.3), value: percent)
                .fixedSize()
                .transition(.opacity)
        }
    }
}

/// The chat's more menu: Rename and Delete above Settings, available once the chat has been
/// saved.
private struct ChatMoreMenu: View {
    let state: AppState
    let thread: AnswerThread
    @Binding var isRenaming: Bool
    /// Leaves the chat, as its back button does; Delete leaves before deleting.
    let onLeave: () -> Void

    var body: some View {
        MoreMenu(state: state) {
            Button("Rename", systemImage: "pencil") { isRenaming = true }
                .disabled(thread.chatID == nil)
            Button("Delete", systemImage: "trash", role: .destructive) {
                guard let id = thread.chatID else { return }
                onLeave()
                state.delete([id])
            }
            .disabled(thread.chatID == nil)
        }
    }
}

/// The sites a web answer drew on, as one capsule: the first source's name and how many more.
/// It opens a menu of every source, each opening its page.
private struct WebSources: View {
    let sources: [WebResult]

    @Environment(\.openURL) private var openURL

    var body: some View {
        if let first = sources.first {
            Menu {
                ForEach(sources, id: \.url) { source in
                    Button { openURL(source.url) } label: {
                        Text(source.displayName)
                        Text(source.title)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(first.displayName)
                        .lineLimit(1)
                        .foregroundStyle(.white.opacity(0.75))
                    if sources.count > 1 {
                        Text("+\(sources.count - 1)")
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(.ultraThinMaterial, in: Capsule())
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help(sources.map(\.title).joined(separator: "\n"))
        }
    }
}

/// A computer-use step that can't be undone ("Press button “Send” in Messages"), with Allow
/// and Don't Allow.
private struct ApprovalCard: View {
    let approval: ActionApproval
    let onChoice: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(approval.summary, systemImage: "hand.raised.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Don't Allow") { onChoice(false) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(.quinary)
                    .clipShape(Capsule())
                Button("Allow") { onChoice(true) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(.white)
                    .clipShape(Capsule())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
    }
}

/// Why computer use couldn't start, with a shortcut to grant Accessibility.
private struct AccessibilityNotice: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Omnis needs Accessibility access to use your apps.", systemImage: "accessibility")
                .font(.system(size: 11))
                .padding(.horizontal, 2)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Settings") { openURL(AccessibilityPermission.settingsURL) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(.quinary)
                .clipShape(Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
    }
}

/// Why the screen wasn't part of an answer, with a shortcut to grant Screen Recording.
private struct ScreenNotice: View {
    let reason: ScreenCaptureError

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(reason.localizedDescription, systemImage: "macwindow")
                .font(.system(size: 11))
                .padding(.horizontal, 2)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            if case .permissionNeeded = reason {
                Button("Open Settings") { openURL(ScreenCaptureError.settingsURL) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(.quinary)
                    .clipShape(Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
    }
}

/// Opens Mail with a feedback message about the answer above, addressed to the developer.
/// The question and answer are filled in so the report has context; the user can edit them
/// before sending.
private struct FeedbackButton: View {
    let question: String
    let answer: String

    @Environment(\.openURL) private var openURL

    private static let address = "david.akhmedbayev@icloud.com"

    var body: some View {
        Button(action: send) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 28, height: 28)
                .background(.ultraThinMaterial, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Send Feedback"))
    }

    private func send() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = Self.address
        components.queryItems = [
            URLQueryItem(name: "subject", value: String(localized: "Omnis Feedback")),
            URLQueryItem(name: "body", value: """


                ---
                Question: \(question)

                Answer: \(answer.prefix(1500))
                """)
        ]
        if let url = components.url { openURL(url) }
    }
}
