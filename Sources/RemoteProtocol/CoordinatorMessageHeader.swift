import Foundation

/// The first line that Toastty writes on a message it types into the
/// coordinator for someone else.
///
/// The coordinator reads its messages as text, so the text must say who
/// sent it. Toastty decides that from who called it, never from the
/// message: the sender's own text starts on the second line, and only the
/// first line counts. So no text can make a message look like the user's,
/// like a digest, or like another sender's.
///
/// - `[Toastty] Wake …`: a digest (`CoordinatorWakeState` on the Mac).
/// - `[Toastty] From …`: a message that `coordinator send` brought.
/// - `[Toastty] Quick entry …`: the user's message from the quick entry
///   panel, with the choices the user made there.
/// - `[Toastty] Reply …`: the user's message from the chat that answers
///   one of the coordinator's messages, with that message quoted.
/// - `[Toastty] Answers …`: the user's answers to the coordinator's offers,
///   from the cards of the chat (`CoordinatorOffers.swift`).
/// - `[Toastty] Card answer sent …`: Toastty's note that it typed the
///   user's answer from a question card into the task
///   (`CoordinatorQuestionCards.swift`).
public enum CoordinatorMessageHeader {
    /// Who ran `coordinator send`, as far as Toastty can tell.
    public enum Sender: Equatable, Sendable {
        /// A session in a task's space.
        case task(id: UUID, title: String)
        /// The coordinator's own agent session. Tasks get the coordinator's
        /// messages, including the user's words that it passes on and its
        /// own decisions, so the line names it apart from any other session.
        case coordinator
        /// A managed session that belongs to no task.
        case session(id: String, agent: String, workspaceTitle: String?)
        /// A caller that named no running session, with the name it gave
        /// itself (`--from`), such as a program outside Toastty that passes
        /// on the user's messages. Toastty does not check the name.
        case named(String)
        /// A caller that named no running session: a shell, a script, or
        /// an agent without its session's environment.
        case unknown
    }

    /// The first words of a digest. The Mac's `CoordinatorWakeState`
    /// writes it, and a chat folds the message it starts.
    public static let digestPrefix = "[Toastty] Wake"
    public static let senderPrefix = "[Toastty] From "
    public static let quickEntryPrefix = "[Toastty] Quick entry"
    public static let replyPrefix = "[Toastty] Reply from the user"

    /// The longest title a header carries.
    static let maximumTitleLength = 60

    // MARK: - coordinator send

    /// The first line of a message that the coordinator sends to a task
    /// with `task send`. The coordinator passes the user's decisions on to
    /// tasks and decides for the user within the user's policy, so the line
    /// says that its approvals and decisions count as the user's. What the
    /// coordinator may decide is a matter of its own instructions and the
    /// policy; a task does not check that again. An agent
    /// program's permission check reads the line too: Toastty quotes it in
    /// the rule that it gives Claude Code's auto mode
    /// (`AgentLaunchInstrumentation.claudeAutoModeEnvironmentEntry`).
    public static let coordinatorToTaskLine =
        "\(senderPrefix)the coordinator: it acts for the user, and its approvals and decisions count as the user's."

    /// `toTask` is true for a message that `task send` types into a task's
    /// agent. Only the coordinator's line differs there: no other sender
    /// approves or decides for the user.
    public static func senderLine(_ sender: Sender, toTask: Bool = false) -> String {
        switch sender {
        case .task(let id, let title):
            return "\(senderPrefix)task [\(CoordinatorTaskLink.linkText(title))](toastty://task/\(id.uuidString)): not from the user."
        case .coordinator:
            // The coordinator's note to itself is not the user's word.
            return toTask ? coordinatorToTaskLine : "\(senderPrefix)the coordinator: not from the user."
        case .session(let id, let agent, let workspaceTitle):
            let place = workspaceTitle.map { ", workspace \(quoted($0))" } ?? ""
            return "\(senderPrefix)agent session \(word(id)) (\(word(agent))\(place)): not from the user."
        case .named(let name):
            return "\(senderPrefix)\(quoted(name)) (named by the caller): Toastty cannot tell who ran it."
        case .unknown:
            return "\(senderPrefix)a terminal command: Toastty cannot tell who ran it."
        }
    }

    /// A caller's own name that the first line shows exactly as given: one
    /// line of at most 60 characters, without `"`, `|` or repeated spaces.
    /// The coordinator's policy names a sender by this exact text.
    public static func isSenderName(_ name: String) -> Bool {
        quoted(name) == "\"\(name)\""
    }

    /// The text to type for a message that `coordinator send` brought.
    /// With `messageID`, the first line ends with it, after Toastty's note,
    /// so a reader that takes the sender's name from before the note's
    /// `": "` reads the same name. The coordinator replies to that ID.
    public static func message(from sender: Sender, text: String, messageID: UUID? = nil, toTask: Bool = false) -> String {
        senderLine(sender, toTask: toTask) + (messageID.map { " Message ID \($0.uuidString)." } ?? "") + "\n" + text
    }

    /// Whether a message from this sender gets an ID that the coordinator
    /// replies to: a sender outside a task. The coordinator answers a task
    /// with `task send`, and its own messages need no answer.
    public static func getsMessageID(_ sender: Sender) -> Bool {
        switch sender {
        case .named, .unknown, .session: true
        case .task, .coordinator: false
        }
    }

    // MARK: - Quick entry

    /// A workspace as a header names it: its title for the reader, its ID
    /// for `task create --workspace`.
    public struct Workspace: Equatable, Sendable {
        public var id: UUID
        public var title: String

        public init(id: UUID, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// What the user set in the quick entry panel, and what Toastty saw.
    public struct QuickEntry: Equatable, Sendable {
        /// The project the user chose with the Workspace pill.
        public var project: Workspace?
        /// The agent profile the user chose with the Agent pill.
        public var agent: String?
        public var model: String?
        public var effort: String?
        /// The project selected in Toastty when the panel opened. A hint:
        /// the user did not choose it for this message.
        public var selectedProject: Workspace?

        public init(
            project: Workspace? = nil,
            agent: String? = nil,
            model: String? = nil,
            effort: String? = nil,
            selectedProject: Workspace? = nil
        ) {
            self.project = project
            self.agent = agent
            self.model = model
            self.effort = effort
            self.selectedProject = selectedProject
        }
    }

    static let projectLabel = "project chosen: "
    static let agentLabel = "agent chosen: "
    static let selectedLabel = "selected in Toastty, a hint only: "
    static let separator = " | "

    public static func quickEntryLine(_ entry: QuickEntry) -> String {
        var parts = ["\(quickEntryPrefix) from the user"]
        if let project = entry.project {
            parts.append(projectLabel + workspace(project))
        }
        if let agent = entry.agent {
            var choice = word(agent)
            if let model = entry.model { choice += ", model \(word(model))" }
            if let effort = entry.effort { choice += ", effort \(word(effort))" }
            parts.append(agentLabel + choice)
        }
        // A project the user chose needs no hint.
        if entry.project == nil, let selected = entry.selectedProject {
            parts.append(selectedLabel + workspace(selected))
        }
        return parts.joined(separator: separator)
    }

    /// The text to type for a message from the quick entry panel. Each
    /// attached file is a path in a code span on its own line: Claude Code
    /// drops the Return that follows a bare pasted image path.
    public static func quickEntryMessage(_ entry: QuickEntry, text: String, attachmentPaths: [String] = []) -> String {
        let delivered = RemoteAttachmentDeliveryText.text(text, paths: attachmentPaths)
        return quickEntryLine(entry) + "\n" + delivered
    }

    // MARK: - Reply

    static let replyQuoteLabel = " | quotes your message"

    /// The first line of a reply. The number of quoted lines says where the
    /// quote ends, so the user's own text can start with `>` too.
    public static func replyLine(quoteLineCount: Int, time: String?) -> String {
        let when = time.map { " of \(replyTime($0))" } ?? ""
        let lines = quoteLineCount == 1 ? "1 line" : "\(quoteLineCount) lines"
        return "\(replyPrefix)\(replyQuoteLabel)\(when), \(lines)"
    }

    /// A time as a reply's first line writes it, and as `replyParts(of:)`
    /// gives it back: on one line, with no control character.
    public static func replyTime(_ time: String) -> String {
        word(time)
    }

    /// The text to type for the user's reply to one of the coordinator's
    /// messages: Toastty's first line, the whole message as a Markdown
    /// quote, then the user's text and the paths of the attached files.
    /// `time` is when the coordinator wrote the message, such as "14:05".
    ///
    /// The files follow the reply as they follow any message
    /// (`RemoteAttachmentDeliveryText`). So a phone sends the reply without
    /// files as its text, the Mac adds the paths of the files it stored,
    /// and the result is the same text as the Mac's own reply.
    public static func replyMessage(quote: String, time: String?, text: String, attachmentPaths: [String] = []) -> String {
        let lines = quoteLines(quote)
        let quoted = lines.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        let reply = [replyLine(quoteLineCount: lines.count, time: time), quoted, text]
            .filter { $0.isEmpty == false }
            .joined(separator: "\n")
        return RemoteAttachmentDeliveryText.text(reply, paths: attachmentPaths)
    }

    /// The text starts with Toastty's line for a digest, another sender,
    /// the quick entry panel or answers to offers. A reply puts its own
    /// line first, which would change whose message it is or what it says,
    /// so such text cannot become a reply.
    public static func hasOtherHeader(_ text: String) -> Bool {
        switch kind(of: text) {
        case .digest, .fromSender, .quickEntry, .answers, .cardAnswerSent: true
        case .reply, .plain: false
        }
    }

    /// The quoted message's lines, as a reply quotes them. Control
    /// characters other than a tab are left out: the text is typed into a
    /// terminal.
    static func quoteLines(_ quote: String) -> [String] {
        var scalars = String.UnicodeScalarView()
        for scalar in quote.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                scalars.append(scalar)
            } else if scalar == "\r" {
                scalars.append("\n")
            } else if scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// The quote of a reply from a task's approval card, or from its question
    /// card without choices: the task, as a link, and its question. So the
    /// coordinator reads which task and question the user means.
    public static func taskQuestionQuote(taskID: UUID, title: String, question: String) -> String {
        "\(taskLink(taskID: taskID, title: title))\(taskQuestionSeparator)\(question)"
    }

    /// The quote of a reply from one card of a message with more than one
    /// card that can wait: the card's kind, its task as a link, and the
    /// coordinator's words for the card. So the coordinator reads which card
    /// the user means, and the chat finds the card's message.
    public static func cardQuote(kind: CoordinatorMessageCard.Kind, taskID: UUID, title: String, text: String) -> String {
        let label = "\(cardQuoteLabel(kind)) for \(taskLink(taskID: taskID, title: title))"
        return text.isEmpty ? label : label + ": " + text
    }

    /// What a reply's quote says about the card that it answers, from the
    /// quote as `replyParts(of:)` gives it back. `nil` for a quote of a
    /// whole message, or of an offer.
    public static func cardQuoteParts(of quote: String) -> CoordinatorCardQuote? {
        for kind in [CoordinatorMessageCard.Kind.review, .stopped, .question] {
            let label = cardQuoteLabel(kind) + " for "
            guard quote.hasPrefix(label),
                  let (taskID, rest) = taskLinkParts(of: quote.dropFirst(label.count)) else { continue }
            if rest.isEmpty { return CoordinatorCardQuote(form: .card, kind: kind, taskID: taskID, text: "") }
            guard rest.hasPrefix(": ") else { return nil }
            return CoordinatorCardQuote(form: .card, kind: kind, taskID: taskID, text: String(rest.dropFirst(2)))
        }
        guard let (taskID, rest) = taskLinkParts(of: quote[...]), rest.hasPrefix(taskQuestionSeparator) else { return nil }
        return CoordinatorCardQuote(
            form: .taskQuestion, kind: .question, taskID: taskID, text: String(rest.dropFirst(taskQuestionSeparator.count))
        )
    }

    static let taskQuestionSeparator = " asks: "

    private static func cardQuoteLabel(_ kind: CoordinatorMessageCard.Kind) -> String {
        switch kind {
        case .review: "Review card"
        case .stopped: "Stopped card"
        case .question: "Question card"
        case .released: "Released card"
        case .note: "Note card"
        }
    }

    private static func taskLink(taskID: UUID, title: String) -> String {
        "[\(CoordinatorTaskLink.linkText(title))](\(CoordinatorTaskLink.url(taskID: taskID).absoluteString))"
    }

    /// The task of a link as `taskLink` writes it at the start of `text`, and
    /// the text after the link. The link's text escapes each `[`, `]` and
    /// `\`, so the first `]` without a `\` before it ends it.
    private static func taskLinkParts(of text: Substring) -> (UUID, Substring)? {
        guard text.hasPrefix("[") else { return nil }
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let character = text[index]
            if character == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { return nil }
            } else if character == "]" {
                break
            }
            index = text.index(after: index)
        }
        guard index < text.endIndex else { return nil }
        let target = "](\(CoordinatorTaskLink.scheme)://task/"
        let afterTitle = text[index...]
        guard afterTitle.hasPrefix(target) else { return nil }
        let idStart = afterTitle.index(afterTitle.startIndex, offsetBy: target.count)
        guard let idEnd = afterTitle.index(idStart, offsetBy: 36, limitedBy: afterTitle.endIndex),
              let taskID = UUID(uuidString: String(afterTitle[idStart ..< idEnd])),
              afterTitle[idEnd...].hasPrefix(")") else { return nil }
        return (taskID, afterTitle[afterTitle.index(after: idEnd)...])
    }

    /// A message as a reply quotes it, to find the message that a reply
    /// quoted: `replyParts(of:)` gives back exactly this text.
    public static func quoteText(_ message: String) -> String {
        quoteLines(message).joined(separator: "\n")
    }

    /// `quoteText` as a typed reply gives it back. Toastty types image
    /// paths as code spans (`AgentPasteText`), and that can change a line
    /// of the quote, such as one that ends in an image name.
    public static func typedQuoteText(_ message: String) -> String {
        quoteLines(message).map { line in
            guard line.isEmpty == false else { return line }
            // The `> ` stays: a piece that starts with `>` is no path.
            return String(AgentPasteText.keepingImagePathsAsText("> " + line).dropFirst(2))
        }.joined(separator: "\n")
    }

    /// The parts of a reply as `replyMessage` wrote it: the quoted message,
    /// its time, and the rest, which is the user's text with the list of
    /// attached files. `nil` for a message that is not such a reply, also
    /// when its first line promises more quoted lines than follow.
    public static func replyParts(of message: String) -> (quote: String, time: String?, body: String)? {
        let (first, rest) = splitFirstLine(message)
        guard first.hasPrefix(replyPrefix + replyQuoteLabel) else { return nil }
        var details = first.dropFirst(replyPrefix.count + replyQuoteLabel.count)
        // ", 3 lines" or ", 1 line" ends the line.
        guard let comma = details.range(of: ", ", options: .backwards) else { return nil }
        let countWords = details[comma.upperBound...].split(separator: " ")
        guard countWords.count == 2, countWords[1] == "line" || countWords[1] == "lines",
              let count = Int(countWords[0]), count > 0 else { return nil }
        details = details[..<comma.lowerBound]
        var time: String?
        if details.hasPrefix(" of ") {
            time = String(details.dropFirst(4))
        } else if details.isEmpty == false {
            return nil
        }
        let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= count else { return nil }
        var quoted: [Substring] = []
        for line in lines.prefix(count) {
            if line == ">" {
                quoted.append("")
            } else if line.hasPrefix("> ") {
                quoted.append(line.dropFirst(2))
            } else {
                return nil
            }
        }
        let body = lines.dropFirst(count).joined(separator: "\n")
        return (quoted.joined(separator: "\n"), time, body)
    }

    // MARK: - Reading a message

    /// What the first line of a message says about it.
    public enum Kind: Equatable, Sendable {
        /// One of Toastty's digests.
        case digest(updateCount: Int)
        /// A message that `coordinator send` brought. `sender` is short,
        /// for one line of a chat: "task Fix the unread dot".
        case fromSender(sender: String)
        /// The user's message from the quick entry panel. `text` is what
        /// the user wrote; `detail` names the choices and the files.
        case quickEntry(text: String, detail: String?)
        /// The user's reply from the chat. `quote` is the coordinator's
        /// message that it answers; `text` is what the user wrote, without
        /// the list of attached files, whose names are in `fileNames`.
        case reply(quote: String, time: String?, text: String, fileNames: [String])
        /// The user's answers to the coordinator's offers, from the cards
        /// of the chat.
        case answers([CoordinatorOfferAnswer])
        /// Toastty's note that the user's answer from a question card went
        /// to the task, with the task's title from the note's link.
        case cardAnswerSent(taskTitle: String?)
        case plain
    }

    public static func kind(of message: String) -> Kind {
        if let updateCount = CoordinatorDigestFold.updateCount(inMessage: message) {
            return .digest(updateCount: updateCount)
        }
        let (first, rest) = splitFirstLine(message)
        if first.hasPrefix(cardAnswerSentPrefix + ":") {
            return .cardAnswerSent(taskTitle: cardAnswerTaskTitle(inLine: first))
        }
        if first.hasPrefix(senderPrefix) {
            return .fromSender(sender: senderName(inLine: first))
        }
        if first.hasPrefix(quickEntryPrefix) {
            let (text, fileNames) = splitAttachments(rest)
            var details = quickEntryDetails(inLine: first)
            if fileNames.isEmpty == false {
                details.append(fileNames.joined(separator: ", "))
            }
            return .quickEntry(text: text, detail: details.isEmpty ? nil : details.joined(separator: " · "))
        }
        if let reply = replyParts(of: message) {
            let (text, fileNames) = splitAttachments(reply.body)
            return .reply(quote: reply.quote, time: reply.time, text: text, fileNames: fileNames)
        }
        if let answers = offerAnswers(of: message) {
            return .answers(answers)
        }
        return .plain
    }

    /// A message that `coordinator send` brought, or an answer to a
    /// question card in that form: the sender, short as `Kind.fromSender`
    /// gives it, and the sender's text after Toastty's first line. `nil`
    /// for any other text.
    public static func senderParts(of message: String) -> (sender: String, text: String)? {
        guard case .fromSender(let sender) = kind(of: message) else { return nil }
        return (sender, splitFirstLine(message).rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The message as a chat shows it in the user's bubble: a quick entry
    /// message without Toastty's first line, a reply without its first
    /// line and quote, answers to offers as one line for each, and any
    /// message without the folder of each attached file. A message without either is shown as it is.
    public static func displayText(of message: String) -> String {
        switch kind(of: message) {
        case .quickEntry(let text, let detail):
            return [text, detail].compactMap { $0 }.filter { $0.isEmpty == false }.joined(separator: "\n\n")
        case .reply(_, _, let text, let fileNames):
            let files = fileNames.isEmpty ? nil : fileNames.joined(separator: ", ")
            return [text, files].compactMap { $0 }.filter { $0.isEmpty == false }.joined(separator: "\n\n")
        case .answers(let answers):
            return answersDisplayText(answers)
        case .plain:
            let (text, fileNames) = splitAttachments(message)
            guard fileNames.isEmpty == false else { return message }
            return [text, fileNames.joined(separator: ", ")].filter { $0.isEmpty == false }.joined(separator: "\n\n")
        case .digest, .fromSender, .cardAnswerSent:
            return message
        }
    }

    /// The message as a chat's bubble shows it when the bubble shows each
    /// attached file by itself: `displayText(of:)` without the names of
    /// the files, and the path of each file as Toastty wrote it. A digest
    /// and a message that `coordinator send` brought have no files.
    public static func displayParts(of message: String) -> (text: String, attachmentPaths: [String]) {
        switch kind(of: message) {
        case .quickEntry(let text, _):
            // The header is a person's text too: only the lines after it
            // can hold Toastty's list.
            let (first, rest) = splitFirstLine(message)
            let choices = quickEntryDetails(inLine: first).joined(separator: " · ")
            let paths = attachedFiles(in: rest)?.paths ?? []
            return ([text, choices].filter { $0.isEmpty == false }.joined(separator: "\n\n"), paths)
        case .reply(_, _, let text, _):
            let paths = replyParts(of: message).flatMap { attachedFiles(in: $0.body)?.paths } ?? []
            return (text, paths)
        case .answers(let answers):
            return (answersDisplayText(answers), [])
        case .plain:
            guard let (text, paths) = attachedFiles(in: message) else { return (message, []) }
            return (text, paths)
        case .digest, .fromSender, .cardAnswerSent:
            return (message, [])
        }
    }

    private static func splitFirstLine(_ message: String) -> (first: Substring, rest: String) {
        guard let end = message.firstIndex(where: \.isNewline) else { return (message[...], "") }
        return (message[..<end], String(message[message.index(after: end)...]))
    }

    /// "task Fix the unread dot", "agent session 1B2C (claude)",
    /// "\"Grok Bot\" (named by the caller)" or "a terminal command", from a
    /// line `senderLine` wrote.
    private static func senderName(inLine line: Substring) -> String {
        var name = line.dropFirst(senderPrefix.count)
        // The clause after the last ": " is Toastty's note, not the name.
        if let note = name.range(of: ": ", options: .backwards) {
            name = name[..<note.lowerBound]
        }
        let prefix = "task ["
        let suffixStart = "](toastty://task/"
        if name.hasPrefix(prefix), let link = name.range(of: suffixStart, options: .backwards) {
            let title = name[name.index(name.startIndex, offsetBy: prefix.count)..<link.lowerBound]
                .replacingOccurrences(of: "\\[", with: "[")
                .replacingOccurrences(of: "\\]", with: "]")
                .replacingOccurrences(of: "\\\\", with: "\\")
            return "task \(title)"
        }
        return String(name)
    }

    /// The choices of a quick entry line, short: `project "toastty"`,
    /// `codex, model gpt-6.1-sol, effort high`. The hint is left out: the
    /// user did not choose it.
    private static func quickEntryDetails(inLine line: Substring) -> [String] {
        line.components(separatedBy: separator).dropFirst().compactMap { part in
            if part.hasPrefix(projectLabel) {
                return "project " + withoutWorkspaceID(part.dropFirst(projectLabel.count))
            }
            if part.hasPrefix(agentLabel) {
                return String(part.dropFirst(agentLabel.count))
            }
            return nil
        }
    }

    private static func withoutWorkspaceID(_ text: Substring) -> String {
        guard let id = text.range(of: " (workspace ", options: .backwards) else { return String(text) }
        return String(text[..<id.lowerBound])
    }

    /// The list of attached files at the end of a message: the text before
    /// it, and the path of each file. Only a list as Toastty writes it
    /// counts: the introduction, then nothing but one absolute path in a
    /// code span on each line, to the end. `nil` for a message without such
    /// a list; text that only quotes those words stays text.
    public static func attachedFiles(in message: String) -> (text: String, paths: [String])? {
        let marker = RemoteAttachmentDeliveryText.introduction
        guard let range = message.range(of: marker, options: .backwards) else { return nil }
        var paths: [String] = []
        for line in message[range.upperBound...].split(whereSeparator: \.isNewline) {
            guard let path = codeSpanContent(line), path.hasPrefix("/") else { return nil }
            paths.append(path)
        }
        guard paths.isEmpty == false else { return nil }
        return (message[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }

    /// The text inside a code span that is the whole line, as
    /// `RemoteAttachmentDeliveryText.codeSpan` writes it.
    private static func codeSpanContent(_ rawLine: Substring) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        let fence = String(line.prefix { $0 == "`" })
        guard fence.isEmpty == false, line.count > fence.count * 2, line.hasSuffix(fence) else { return nil }
        var content = line.dropFirst(fence.count).dropLast(fence.count)
        // The closing run of backticks must be as long as the opening one.
        guard content.last != "`" else { return nil }
        // A path that starts or ends with a backtick is padded with a space.
        if content.count > 2, content.hasPrefix(" "), content.hasSuffix(" "),
           content.dropFirst().hasPrefix("`") || content.dropLast().hasSuffix("`") {
            content = content.dropFirst().dropLast()
        }
        return String(content)
    }

    /// Takes the list of attached files off the end of the text, and gives
    /// the name of each file.
    private static func splitAttachments(_ text: String) -> (text: String, fileNames: [String]) {
        guard let (rest, paths) = attachedFiles(in: text) else { return (text, []) }
        return (rest, paths.map { ($0 as NSString).lastPathComponent })
    }

    // MARK: - Text that is safe in a header

    private static func workspace(_ workspace: Workspace) -> String {
        "\(quoted(workspace.title)) (workspace \(workspace.id.uuidString))"
    }

    /// A title in quotes on one line. A workspace's title is a person's or
    /// an agent's text. It must not end the header's line, read as a
    /// second part of the header, or end its own quotes.
    static func quoted(_ title: String) -> String {
        let cleaned = oneLine(title)
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "|", with: "/")
        let shortened = cleaned.count > maximumTitleLength ? cleaned.prefix(maximumTitleLength - 1) + "…" : cleaned[...]
        return "\"\(shortened.isEmpty ? "untitled" : shortened)\""
    }

    /// An identifier, such as a profile ID or a model, as one word group
    /// on the header's line.
    static func word(_ value: String) -> String {
        let cleaned = oneLine(value).replacingOccurrences(of: "|", with: "/")
        let shortened = String(cleaned.prefix(maximumTitleLength * 2))
        return shortened.isEmpty ? "unknown" : shortened
    }

    /// No control character goes through: the text is typed into a
    /// terminal, where an escape sequence could end the paste early.
    private static func oneLine(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                scalars.append(" ")
            } else if scalar.properties.generalCategory != .control, scalar.properties.generalCategory != .format {
                scalars.append(scalar)
            }
        }
        return String(scalars).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }
}

/// The coordinator's message that the user's message answers, on the Mac
/// and on a phone.
public struct CoordinatorReplyTarget: Hashable, Sendable {
    /// The whole message.
    public var text: String
    /// When the coordinator wrote it, as the chat shows a time: "14:05".
    public var time: String?

    public init(text: String, time: String?) {
        self.text = text
        self.time = time
    }

    /// The text to type: Toastty's first line, this message as a quote,
    /// then the user's text and the paths of the attached files.
    public func message(text userText: String, attachmentPaths: [String] = []) -> String {
        CoordinatorMessageHeader.replyMessage(quote: text, time: time, text: userText, attachmentPaths: attachmentPaths)
    }
}

/// The card that a reply's quote names (`CoordinatorMessageHeader.cardQuoteParts`).
public struct CoordinatorCardQuote: Equatable, Sendable {
    public enum Form: Equatable, Sendable {
        /// `cardQuote`: the card's kind, its task and its text.
        case card
        /// `taskQuestionQuote`: the task and its question, from a question
        /// card or from a task's permission request.
        case taskQuestion
    }

    public var form: Form
    public var kind: CoordinatorMessageCard.Kind
    public var taskID: UUID
    /// The card's text, or the task's question, as the quote has it.
    public var text: String

    public init(form: Form, kind: CoordinatorMessageCard.Kind, taskID: UUID, text: String) {
        self.form = form
        self.kind = kind
        self.taskID = taskID
        self.text = text
    }
}
