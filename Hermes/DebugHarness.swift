#if DEBUG
import SwiftUI
import UIKit
import os

// A UI verification harness. It exists only in Debug builds and only
// starts when the app is launched with `-uiHarness YES`; the normal
// launch path is untouched. Nothing here draws its own copy of a
// production view: the cards are RequestCard, the history is
// ProfileView, and every fixture reaches them through the same chat
// handlers a real host would drive. Only the host is replaced.
//
// Launch arguments:
//   -uiHarness YES              start the harness instead of RootView
//   -harnessPage cards|activity|conversation|...   which page to open (default cards)
//   -harnessScenario static|streaming|commentary|replay   what the conversation page shows

func isUIHarnessLaunch(_ arguments: [String]) -> Bool {
    guard let index = arguments.firstIndex(of: "-uiHarness"),
          arguments.indices.contains(index + 1) else { return false }
    return arguments[index + 1] == "YES"
}

let uiHarnessActive: Bool = isUIHarnessLaunch(ProcessInfo.processInfo.arguments)

/// Stands in for the Hermes host. Answers are decided by request id so a
/// fixture's behaviour is fixed and visible:
///   req-await   waits until released (an answer in flight)
///   req-fail    is refused while `failing` is on (a failed send)
///   req-expired answers "nothing unblocked"
/// everything else is accepted.
@MainActor
final class HarnessGateway: HermesGateway {
    var failing = true
    var onCall: ((String) -> Void)?
    private var held: CheckedContinuation<Void, Never>?

    func releaseHeld() {
        held?.resume()
        held = nil
    }

    override func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> [String: Any] {
        let id = params["request_id"] as? String ?? "?"
        let choice = params["choice"] as? String ?? "?"
        onCall?("\(method) \(id) choice=\(choice)")
        // The durable outbox requires a positive prompt admission, not an
        // approval-resolution receipt. The synthetic turn remains open.
        if method == "prompt.submit" {
            guard params["session_id"] as? String == "keyboard",
                  let text = params["text"] as? String, !text.isEmpty,
                  params["queued"] as? Bool == true else {
                throw HermesRPCError(code: -1, message: "Invalid keyboard fixture submission")
            }
            return ["status": "streaming"]
        }
        if id == "req-await" { await withCheckedContinuation { held = $0 } }
        if id == "req-fail" && failing { throw HermesRPCError(code: -1, message: "Harness host unreachable") }
        if id == "req-expired" { return ["resolved": 0] }
        return ["resolved": 1]
    }
}


@MainActor
final class HarnessModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var calls: [String] = []
    @Published var seeded = false
    @Published var didFinishAway = false
    @Published var hostFailing = true { didSet { gateway.failing = hostFailing } }

    let gateway = HarnessGateway()
    let chat: HermesChat
    let presence = PresenceStore(persistHistory: false)
    // Never import the simulator's saved production account into a fixture.
    let connection = HermesConnection(loadSavedServer: false, offlineFixture: true)
    private static let conversationServer = StoredHermesServer(
        address: "https://ui-fixture.invalid", username: "fixture", password: "",
        installID: "coco-ui-fixture-v2", version: nil, profile: "default")

    init() {
        let conversation = UserDefaults.standard.string(forKey: "harnessPage") == "conversation"
        let scenario = UserDefaults.standard.string(forKey: "harnessScenario") ?? "static"
        // Only the explicit cold-return pair shares a disposable cache.
        let cacheName = conversation && ["returning", "coldReturn"].contains(scenario)
            ? "UITestTranscript-return-v2" : "UITestTranscript-" + UUID().uuidString
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(cacheName, isDirectory: true)
        chat = HermesChat(gateway: gateway, cache: ConversationCache(directory: directory),
                          makeGateway: { HarnessGateway() })
        if conversation {
            connection.configureForOutboxTest(Self.conversationServer, connected: true)
        }
        gateway.onCall = { [weak self] in self?.calls.append($0) }
        chat.configure(connection: connection, presence: presence,
                       append: { [weak self] in
                           guard let self else { return }
                           messages.insert($0, at: ConversationMerge.appending($0, to: messages, streamingID: chat.streamingMessageID))
                           syncOpen() },
                       update: { [weak self] id, change in
                           guard let self, let index = messages.firstIndex(where: { $0.id == id }) else { return }
                           change(&messages[index])
                           syncOpen()
                       },
                       replaceAll: { [weak self] in self?.messages = $0; self?.syncOpen() },
                       remove: { [weak self] id in self?.messages.removeAll { $0.id == id }; self?.syncOpen() },
                       provide: { [weak self] in self?.messages ?? [] })
        // Attachment I/O is synthetic as well; individual scenarios can
        // provide scoped bytes through the real presentation read seam.
        AttachmentImages.shared.fetchResult = { _, _ in .unavailable }
        AttachmentImages.shared.fetchFile = { _, _ in nil }
        if conversation {
            switchFixtureConversation(to: "harness")
        } else {
            chat.runtimeID = "harness"
        }
    }

    private func fixtureConversationID(_ session: String) -> String {
        let server = Self.conversationServer
        return HermesChat.cacheID(server.address, server.profileName, session)
    }

    private func switchFixtureConversation(to session: String) {
        chat.switchForLayoutTest(to: session, conversationID: fixtureConversationID(session))
    }

    func message(_ requestID: String) -> ChatMessage? {
        messages.first { $0.request?.requestID == requestID }
    }

    private func syncOpen() {
        let open = OpenRequest.from(messages)
        if presence.openRequests != open { presence.openRequests = open }
    }

    /// A host approval, delivered the way the host delivers one.
    private func ask(_ id: String, command: String, description: String) {
        chat.handleServerRequest([
            "method": "approval", "id": "env-\(id)",
            "params": ["request_id": id, "command": command, "description": description],
        ])
    }

    private func answer(_ id: String, _ choice: String) async {
        guard let message = message(id) else { return }
        await chat.answerAndWait(messageID: message.id, choice: choice)
    }

    func cancel(_ ids: [String]) {
        chat.handleEvent(["type": "approval.cancelled",
                          "payload": ["session_id": "harness", "stored_session_id": "harness",
                                      "reason": "interrupt", "cancelled_count": ids.count, "request_ids": ids]])
    }

    /// The question card and an attachment, for looking at in both themes.
    func seedQuestions() {
        guard !seeded else { return }
        seeded = true
        chat.handleServerRequest(["method": "clarify", "id": "env-q1", "params": [
            "request_id": "q-choices", "questions": [["qid": "a", "question": "Which of these should I do first?",
                                                       "choices": ["Fix the sidebar animation", "Add the attachment cards", "Both, in that order"]],
                                                      ["qid": "b", "question": "Second question?", "choices": ["Yes", "No"]]]]])
        chat.handleServerRequest(["method": "clarify", "id": "env-q2", "params": [
            "request_id": "q-free", "question": "What should the new chat be called?"]])
        chat.handleServerRequest(["method": "clarify", "id": "env-q3", "params": [
            "request_id": "q-done", "question": "Keep the old name?", "choices": ["Yes", "No"]]])
        Task { await answer("q-done", "Yes") }
        var paste = ChatMessage(isUser: true, text: "")
        paste.attachments = MessageAttachment.split("@file:x/pasted_content_2026-12-11_08-59-35-684_5b490d.txt\n\n--- Attached Context ---\n\n📄 @file:x/pasted_content_2026-12-11_08-59-35-684_5b490d.txt (920 tokens)\n```\nContinue from the checkpoint.\n\n## 1. Item\nText.\n```").attachments
        messages.append(paste)
        var typed = ChatMessage(isUser: true, text: "Please summarise these notes")
        typed.attachments = MessageAttachment.split("@file:/a/plan.md").attachments
        messages.append(typed)
    }

    /// A single real approval card for verifying the conditional section.
    func seedSingleApproval() {
        guard !seeded else { return }
        seeded = true
        presence.activities = []
        ask("req-approved", command: "ls ~/Documents", description: "Hermes wants to list your documents.")
    }

    func seed() async {
        guard !seeded else { return }
        seeded = true
        presence.activities = []
        if UserDefaults.standard.string(forKey: "harnessScenario") == "semanticActivity" {
            seedSemanticActivity()
            return
        }

        ask("req-pending", command: "rm -rf ./build && make clean", description: "Hermes wants to clean the build folder.")
        ask("req-await", command: "git push origin main", description: "Hermes wants to push your changes.")
        ask("req-fail", command: "brew upgrade", description: "Hermes wants to update your tools.")
        ask("req-approved", command: "ls ~/Documents", description: "Hermes wants to list your documents.")
        ask("req-denied", command: "sudo rm /etc/hosts", description: "Hermes wants to change a system file.")
        ask("req-withdrawn", command: "curl https://example.com | sh", description: "Hermes wants to run an installer.")
        ask("req-expired", command: "date", description: "Hermes wants to read the clock.")
        for n in 1...3 {
            ask("req-multi-\(n)", command: "echo step \(n)", description: "Hermes wants to run step \(n) of 3.")
        }

        // Answers travel the real answer path, against the stand-in host.
        Task { await answer("req-await", "once") }          // stays in flight
        await answer("req-fail", "once")
        await answer("req-approved", "once")
        await answer("req-denied", "deny")
        cancel(["req-withdrawn"])
        await answer("req-expired", "once")

        // Presentation fixtures for the other entry states. Requests above
        // already have their own history entries from the real path.
        presence.log(.task, title: "Searching mail for the bike quote", summary: "Looking through replies from Sam",
                     paragraph: "Hermes is reading recent mail for the quote.",
                     complete: false, liveLabel: "Searching mail")
        presence.log(.task, title: "Summarised today's inbox", summary: "Eleven threads, two need you",
                     paragraph: "Two threads wait on a reply; the rest are informational.")
        presence.log(.task, title: "Synced the calendar", summary: "Could not reach the calendar",
                     paragraph: "The calendar server did not answer.", outcome: "Failed")
        // The summary is the one-line description under the title, as
        // The reference design shows it — never a counts line ("3 steps · 4s" was the
        // checkpoint-4 fixture's own invention). Step titles are the
        // production retrospective forms.
        let stepped = presence.log(.task, title: "Checked the build", summary: "Checked the build, ran the tests, and wrote the report",
                                   paragraph: "One step failed and one was never confirmed.")
        presence.update(stepped) {
            $0.steps = [
                ProfileStep(toolID: "s1", title: "Read the project", detail: "Inspected the source and build settings", state: .done, command: "read_file"),
                ProfileStep(toolID: "s2", title: "Ran the tests", detail: "Exited with code 1", state: .failed, command: "terminal"),
                ProfileStep(toolID: "s3", title: "Wrote the report", detail: "Final report for the build check", state: .pending, command: "write_file"),
            ]
        }
        let review = presence.newActivityWork(conversation: "fixture-review", prompt: "Review checkpoint files",
                                              submission: nil, legacy: true)
        let read = ActivityWork.operation(name: "read_file", args: ["path": "/private/fixture/GOAL.md"])
        let search = ActivityWork.operation(name: "search_files", args: ["pattern": "Swift files"])
        presence.updateWork(review) { work in
            work.reduce(.planUpdated([.init(content: "Unrun fixture objective", status: "pending")]), sequence: 1)
            work.reduce(.callStarted("review-read", read.label, operation: read), sequence: 2)
            work.reduce(.callFinished("review-read", read.label, .decode([
                "name": "read_file", "is_error": false, "duration_s": 0.047,
                "result": ["content": "PRIVATE FIXTURE OUTPUT"]
            ]), wire: true, operation: read), sequence: 3)
            work.reduce(.callStarted("review-search", search.label, operation: search), sequence: 4)
            work.reduce(.callFinished("review-search", search.label, .decode([
                "name": "search_files", "is_error": false, "result": ["total_count": 0]
            ]), wire: true, operation: search), sequence: 5)
            work.reduce(.ending(.complete, userRow: nil), sequence: 6)
        }
        if UserDefaults.standard.string(forKey: "harnessScenario") == "webActivity" {
            let weather = presence.newActivityWork(conversation: "fixture-weather", prompt: "How’s the weather today?",
                                                   submission: nil, legacy: true)
            let web = ActivityWork.operation(name: "web_search", args: ["query": "weather in Lisbon"])
            presence.updateWork(weather) { work in
                work.reduce(.callStarted("forecast", web.label, operation: web), sequence: 1)
                work.reduce(.callFinished("forecast", web.label, .decode(["name": "web_search", "is_error": false]),
                                          wire: true, operation: web), sequence: 2)
                work.reduce(.ending(.complete, userRow: nil), sequence: 3)
            }
        }
        // An ordinary conversational turn: tracked like any execution,
        // but with no work evidence it never reaches the history.
        let greeting = presence.newActivityWork(conversation: "fixture-chat", prompt: "Good morning!",
                                                submission: nil, legacy: true)
        presence.updateWork(greeting) { $0.reduce(.ending(.complete, userRow: nil), sequence: 1) }
        seedDelegation()
        presence.log(.task, title: "Drafted the follow-up to Sam", summary: "Stopped before it was finished",
                     paragraph: "The run was stopped from the chat.", outcome: "Stopped")
    }
}

extension HarnessModel {
    /// Delegated children through the same event path a host drives:
    /// batch one ends four different ways and one is still working;
    /// batch two reuses index 0 and was interrupted.
    func seedDelegation() {
        chat.handleEvent(["type": "message.start", "payload": [:]])
        func frame(_ type: String, _ index: Int, _ goal: String, _ extra: [String: Any] = [:], delegation: String = "deleg-1", count: Int = 5) {
            chat.handleEvent(["type": "subagent." + type, "payload": [
                "goal": goal, "task_count": count, "task_index": index,
                "subagent_id": "\(delegation)-sa-\(index)", "delegation_id": delegation, "depth": 0,
            ].merging(extra) { $1 }])
        }
        let goals = ["Read the changelog", "Run the unit tests", "Check the lockfile", "Fetch the release notes", "Summarise the diff"]
        for (i, goal) in goals.enumerated() { frame("start", i, goal) }
        frame("complete", 0, goals[0], ["status": "completed", "duration_seconds": 3.9, "summary": "Three entries since 1.4"])
        frame("complete", 1, goals[1], ["status": "failed", "duration_seconds": 12.0])
        frame("complete", 2, goals[2], ["status": "timeout", "duration_seconds": 60.0])
        frame("tool", 3, goals[3], ["tool_name": "web_extract"])
        frame("start", 0, "Draft the reply", delegation: "deleg-2", count: 1)
        frame("complete", 0, "Draft the reply", ["status": "interrupted", "duration_seconds": 1.2], delegation: "deleg-2", count: 1)
    }

    /// A delegated turn that finishes, then the host's wake for it,
    /// driven through the real chat handler. The wake carries no
    /// execution stamp: it must still resolve to the parent by
    /// ownership, and the notice must stay in Activity, not the
    /// transcript. (Legacy connection: subagent frames carry the open
    /// turn, as they did on the old transport.)
    func seedDelegationLive() {
        chat.handleEvent(["type": "message.start", "payload": ["turn_id": "t1"]])
        func frame(_ type: String, _ index: Int, _ goal: String, _ extra: [String: Any] = [:]) {
            chat.handleEvent(["type": "subagent." + type, "payload": [
                "goal": goal, "task_index": index, "task_count": 2, "depth": 0, "turn_id": "t1",
                "subagent_id": "dlg-sa-\(index)", "delegation_id": "dlg-live",
            ].merging(extra) { $1 }])
        }
        frame("start", 0, "Read the changelog")
        frame("start", 1, "Run the unit tests")
        frame("complete", 0, "Read the changelog", ["status": "completed", "summary": "Three entries since 1.4"])
        frame("complete", 1, "Run the unit tests", ["status": "failed"])
        chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "turn_id": "t1"]])
        chat.handleEvent(["type": "message.start", "payload": [
            "turn_id": "w1", "display_kind": "async_delegation_complete",
            "display_text": "Subagent Tasks Completed: Read the changelog; Run the unit tests (2 tasks)",
            "text": "[ASYNC DELEGATION COMPLETE — dlg-live] both finished",
        ]])
        // The wake's own closing frame: it belongs to the bound
        // parent, so it must not open a second entry or a bubble.
        chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "turn_id": "w1"]])
    }

    var delegationAnchor: UUID? { chat.streamingMessageID }
}

// MARK: - The conversation page

extension HarnessModel {
    /// The host's Markdown reply, with the blank lines a segment carries at its edges.
    static let markdownReply = """


    ## What I found

    The host stamps every frame with a **turn id**, a *segment* and an offset, so a frame sent twice can be told from a new one. Here is the short version:

    - The ledger admits frames by identity, with `inline code` in it
    - Remarks move to Activity ([the notes](https://example.com))
    - Everything else stays in the chat

    1. Read the frame
    2. Decide what it is

    | Part | Status |
    |:--|--:|
    | Ledger | Done |
    | Markdown | Done |
    | Images | Next |

    > A quoted line from the host's documentation.

    ```swift
    var ledger = TurnLedger()
    ledger.begin(payload)
    ```

    ---

    That is all of it.


    """

    /// A conversation of the kinds a real one holds, drawn by the real
    /// chat view: his short and long messages, replies with and without
    /// structure, blank lines at the edges, a paste and a file.
    func seedConversation(_ scenario: String) {
        guard !seeded else { return }
        seeded = true
        presence.activities = []
        switch scenario {
        case "streaming": streamingScenario()
        case "commentary": commentaryScenario()
        case "replay": replayScenario()
        case "images": imagesScenario()
        case "reader":
            switchFixtureConversation(to: "manual-follow")
            messages = (0..<24).map { ChatMessage(isUser: $0.isMultiple(of: 2), text: "Line \($0)") }
            messages.append(said("What is on today?"))
            deliver("message.start", ["turn_id": "layout", "reply_expected": true])
            deliver("message.delta", ["turn_id": "layout", "text": "Morning notes", "segment": 0, "offset": 0])
        case "keyboard", "keyboardPasteShort", "keyboardPasteLong":
            switchFixtureConversation(to: "keyboard")
            messages = (0..<14).map { ChatMessage(isUser: $0.isMultiple(of: 2), text: "Line \($0)") }
            #if targetEnvironment(simulator)
            // Explicit disposable UI-test scenario only. Seed synthetic data
            // in the app process, so native Paste is tested without importing
            // the runner's clipboard or depending on cross-app paste prompts.
            if scenario != "keyboard" {
                let content = scenario == "keyboardPasteShort"
                    ? "Native paste fixture 42"
                    : String(repeating: "Synthetic long paste fixture. ", count: 70)
                UIPasteboard.general.setItems([["public.utf8-plain-text": content]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
            }
            #endif
        case "returning", "coldReturn":
            if scenario == "returning" {
                for key in ["return-A", "return-B"] {
                    chat.cache.remove(fixtureConversationID(key), owner: ConversationOwner(Self.conversationServer))
                }
            }
            switchFixtureConversation(to: "return-A")
            if scenario == "returning" {
                messages = [said("Any rain?"), reply("Dry until noon."), said("What is on today?")]
                deliver("message.start", ["turn_id": "layout", "reply_expected": true])
                deliver("message.delta", ["turn_id": "layout", "text": "Morning notes", "segment": 0, "offset": 0])
            }
        case "markdown": markdownScenario()
        case "attachments": attachmentsScenario()
        default: messagesScenario()
        }
    }

    private func said(_ text: String) -> ChatMessage { ChatMessage(isUser: true, text: text) }
    private func reply(_ text: String) -> ChatMessage { ChatMessage(isUser: false, text: text) }

    /// The same Markdown tail arrives as deltas and later as full host history.
    private static let more = """


    ## Today
    - A morning appointment in the city centre.
    - Take the train back before lunch.

    | Time | Place |
    | --- | --- |
    | 09:00 | Central station |
    | 11:00 | Town hall |

    End of schedule.
    """

    func growReply() {
        deliver("message.delta", ["turn_id": "layout", "text": Self.more, "segment": 0,
                                  "offset": "Morning notes".utf8.count])
    }

    func switchTranscript() {
        if chat.shownID == fixtureConversationID("return-A") {
            switchFixtureConversation(to: "return-B")
            if messages.isEmpty { messages = [said("Other question"), reply("Other answer")] }
            if chat.backgroundRuns[fixtureConversationID("return-A")] != nil {
                gateway.onEvent?(["type": "message.complete", "payload": ["turn_id": "layout", "status": "complete"]])
                gateway.onEvent?(["type": "session.info", "payload": ["running": false]])
                didFinishAway = chat.backgroundRuns[fixtureConversationID("return-A")] == nil
            }
        } else {
            switchFixtureConversation(to: "return-A")
            reconcileReturn(full: false)
        }
    }

    func reconcileReturn(full: Bool) {
        let rows = ["Any rain?", "Dry until noon.", "What is on today?", "Morning notes" + (full ? Self.more : ""),
                    "Which train?", "The local train."].enumerated().map { index, text in
            ["role": index.isMultiple(of: 2) ? "user" : "assistant", "content": text, "messageId": "r-\(index)"]
        }
        messages = ConversationMerge.merge(current: messages, incoming: HermesChat.transcript(from: rows),
                                           streamingID: chat.streamingMessageID)
        chat.persistConversation(messages)
    }

    private func messagesScenario() {
        messages = [
            said("Hi"),
            reply("Hello! How can I help you today?"),
            said("Can you check my calendar for Friday and tell me whether I have time for a long lunch with Sam, or if the afternoon is already full of meetings?"),
            reply("Friday is open until two, then you have the planning call and a dentist appointment, so lunch with Sam fits between twelve and one thirty if you leave the office by half past eleven."),
            said("\n\nOk, thanks\n\n"),
            reply("\n\n\nDone. I put it in your calendar and told Sam.\n\n"),
        ]
    }

    private func markdownScenario() {
        messages = [said("What did you find?"), reply(Self.markdownReply)]
    }

    private func attachmentsScenario() {
        var paste = ChatMessage(isUser: true, text: "")
        paste.attachments = MessageAttachment.split("@file:x/pasted_content_2026-12-11_08-59-35-684_5b490d.txt\n\n--- Attached Context ---\n\n📄 @file:x/pasted_content_2026-12-11_08-59-35-684_5b490d.txt (920 tokens)\n```\nContinue from the checkpoint.\n```").attachments
        messages.append(paste)
        var typed = ChatMessage(isUser: true, text: "Please summarise these notes")
        typed.attachments = MessageAttachment.split("@file:/a/plan.md").attachments
        messages.append(typed)
    }

    /// A picture drawn in code, so the page needs no files.
    private static func picture(width: CGFloat, height: CGFloat, hue: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1 // Fixture dimensions are pixels, not device-scale points.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.jpegData(withCompressionQuality: 0.9) { context in
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor,
                          UIColor(hue: (hue + 0.18).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.75, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
            UIColor.white.withAlphaComponent(0.85).setStroke()
            let frame = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: width * 0.12, dy: height * 0.12)
            let path = UIBezierPath(roundedRect: frame, cornerRadius: min(width, height) * 0.08)
            path.lineWidth = max(width, height) * 0.01
            path.stroke()
        }
    }

    /// Pictures and files of every shape: a wide photo with words, a tall
    /// one alone, a mix of picture, file and paste, and one the host cannot give back.
    private func imagesScenario() {
        let wide = "/host/cache/wide.jpg", tall = "/host/cache/tall.jpg"
        let scope = chat.attachmentScope
        let wideData = Self.picture(width: 1600, height: 900, hue: 0.08)
        let tallData = Self.picture(width: 600, height: 1000, hue: 0.55)
        // Supply fresh bytes rather than assuming a recoverable cache entry
        // survives memory admission or counts as a verified host read.
        AttachmentImages.shared.fetchResult = { requestedScope, path in
            guard requestedScope == scope else { return .unavailable }
            switch path {
            case wide: return .bytes(wideData)
            case tall: return .bytes(tallData)
            default: return .unavailable
            }
        }
        func image(_ name: String, _ path: String) -> MessageAttachment {
            MessageAttachment(kind: .image, name: name, path: path, content: nil, tokens: nil, isPaste: false)
        }
        var first = ChatMessage(isUser: true, text: "What do you make of this one?")
        first.attachments = [image("wide.jpg", wide)]
        var second = ChatMessage(isUser: true, text: "")
        second.attachments = [image("tall.jpg", tall)]
        var mixed = ChatMessage(isUser: true, text: "All of these, please")
        mixed.attachments = [image("wide.jpg", wide),
                             MessageAttachment.split("@file:/a/plan.md").attachments[0],
                             image("gone.jpg", "/host/cache/gone.jpg")]
        messages = [first,
                    ChatMessage(isUser: false, text: "A warm gradient with a thin white frame, orange into purple."),
                    second, mixed]
    }

    private func deliver(_ type: String, _ payload: [String: Any]) {
        chat.handleEvent(["type": type, "payload": payload])
    }

    /// A reply caught half way: a table whose divider has not arrived and a
    /// list marker with nothing after it.
    private func streamingScenario() {
        messages = [ChatMessage(isUser: true, text: "Give me the status as a table")]
        deliver("message.start", ["turn_id": "t1", "reply_expected": true])
        let text = "\n\nHere is where things stand.\n\n- The ledger is in\n- Replies render as blocks\n\n| Part | Status |\n|:--|--:|\n| Ledger | Done |\n| Markd"
        deliver("message.delta", ["text": text, "turn_id": "t1", "segment": 0, "offset": 0])
    }

    /// A turn with remarks between tool calls, played through the real handlers.
    private func commentaryScenario() {
        messages = [ChatMessage(isUser: true, text: "Fix the toggle")]
        deliver("message.start", ["turn_id": "t1"])
        deliver("message.delta", ["text": "\n\nBSD sed rejected the one-line insert, so I'll add it with python instead.", "turn_id": "t1", "segment": 0, "offset": 0])
        deliver("message.interim", ["turn_id": "t1", "segment": 0, "already_streamed": true])
        deliver("tool.start", ["tool_id": "c1", "name": "terminal"])
        deliver("tool.complete", ["tool_id": "c1", "name": "terminal"])
        deliver("message.delta", ["text": "\n\nThe host has a process.list call. I'll read its contract first.", "turn_id": "t1", "segment": 1, "offset": 0])
        deliver("message.interim", ["turn_id": "t1", "segment": 1, "already_streamed": true])
        deliver("tool.start", ["tool_id": "c2", "name": "read_file"])
        deliver("tool.complete", ["tool_id": "c2", "name": "read_file"])
        let answer = "\n\nThe toggle is wired: it saves its state and the setting survives a relaunch."
        deliver("message.delta", ["text": answer, "turn_id": "t1", "segment": 2, "offset": 0])
        deliver("message.complete", ["status": "complete", "text": answer])
    }

    /// The same frames twice, as a reconnect replay would send them.
    private func replayScenario() {
        messages = [ChatMessage(isUser: true, text: "Say hello")]
        deliver("message.start", ["turn_id": "t1"])
        for _ in 0..<2 {
            deliver("message.start", ["turn_id": "t1"])
            deliver("message.delta", ["text": "Hello", "turn_id": "t1", "segment": 0, "offset": 0])
            deliver("message.delta", ["text": " there, nice to meet you.", "turn_id": "t1", "segment": 0, "offset": 5])
        }
        deliver("message.complete", ["status": "complete", "text": "Hello there, nice to meet you."])
    }
}

/// The real chat view over the stand-in host.
struct ConversationHarness: View {
    @ObservedObject var model: HarnessModel
    @State private var scrolledUp = false
    @State private var trigger = 0
    @State private var quote: String?
    @State private var draft: String?

    var body: some View {
        ChatView(messages: $model.messages, scrolledUp: $scrolledUp, scrollTrigger: $trigger,
                 replyQuote: $quote, draft: $draft, focusToken: 0, heldID: nil,
                 onHold: { _, _ in }, onReply: { quote = $0.text })
        .background(Color.page)
        // Keep the production composer's own accessibility identifier;
        // a parent identifier can be inherited by SwiftUI descendants.
    }
}

struct UIHarnessView: View {
    @Environment(\.colorScheme) private var fixtureColorScheme
    @StateObject private var model = HarnessModel()
    @StateObject private var connectorsStore = ConnectorsStore()
    @StateObject private var usageStore = UsageStore()
    @State private var page = UserDefaults.standard.string(forKey: "harnessPage") ?? "cards"
    @State private var activityStage = 0
    @State private var showApprovalProfile = false

    private var singleApprovalFixture: Bool {
        UserDefaults.standard.string(forKey: "harnessScenario") == "singleApproval"
    }

    private var liveActivityFixture: Bool {
        page == "activity" && UserDefaults.standard.string(forKey: "harnessScenario") == "liveActivityTitles"
    }

    private var profileRespondingFixture: Bool {
        page == "activity" && UserDefaults.standard.string(forKey: "harnessScenario") == "profileResponding"
    }

    private func advanceProfileFixture() {
        guard activityStage < 3 else { return }
        func emit(_ type: String, _ payload: [String: Any]) {
            model.chat.handleEvent(["type": type, "payload": payload])
        }
        func start(_ id: String, _ file: String) {
            emit("tool.start", ["tool_id": id, "name": "read_file", "args": ["path": file]])
        }
        func finish(_ id: String) {
            emit("tool.complete", ["tool_id": id, "name": "read_file", "is_error": false])
        }
        switch activityStage {
        case 0:
            model.presence.shownConversation = model.chat.shownID ?? model.chat.runtimeID
            emit("message.start", ["turn_id": "profile-fixture"])
            start("layout", "Layout.swift")
        case 1:
            finish("layout")
            start("model", "Model.swift")
        default:
            finish("model")
            emit("message.complete", ["status": "completed", "text": "Reviewed both files."])
        }
        activityStage += 1
    }

    private func advanceActivityFixture() {
        guard activityStage < 2 else { return }
        let identity: [String: Any] = ["session_id": "runtime", "authority_epoch": 1,
                                         "execution_generation": 1, "admission_id": "activity-fixture"]
        func emit(_ type: String, _ payload: [String: Any] = [:]) {
            let event = identity.merging(["type": type, "payload": payload]) { _, new in new }
            _ = model.presence.applyActivity(event, conversation: "fixture", session: "runtime",
                                             canonical: true, preferred: nil)
        }
        let call: [String: Any] = ["tool_call_id": "read", "name": "read_file", "args": ["path": "Layout.swift"]]
        if activityStage == 0 {
            model.presence.shownConversation = "fixture"
            emit("message.start")
            emit("tool.start", call)
        } else {
            emit("tool.complete", call.merging(["is_error": false]) { _, new in new })
            emit("message.complete", ["status": "completed"])
        }
        activityStage += 1
    }

    var body: some View {
        Group {
            if singleApprovalFixture {
                // Keep the original card hierarchy mounted underneath the
                // same native presentation used by the app's RootView.
                cards
            } else if page == "questions" {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(model.messages) { message in
                            if let request = message.request {
                                RequestCard(message: message, request: request)
                            } else {
                                UserBubble(text: message.text, scope: model.chat.attachmentScope, attachments: message.attachments)
                            }
                        }
                    }
                    .padding(16)
                }
                .background(Color.groupedPage)
            } else if page == "header" {
                HeaderHarness(model: model)
            } else if page == "activity" {
                ProfileView(topInset: topSafeInset(), close: { page = "cards" })
            } else if page == "settings" {
                SettingsView()
            } else if page == "delegation" {
                ScrollView {
                    if let anchor = model.delegationAnchor { DelegationCard(anchor: anchor).padding(16) }
                }
                .background(Color.groupedPage)
            } else if page == "recording" {
                RecordingHarness()
            } else if page == "conversation" {
                ConversationHarness(model: model)
            } else {
                cards
            }
        }
        .safeAreaInset(edge: .bottom) {
            if singleApprovalFixture {
                Button("Activity") { showApprovalProfile = true }
                    .buttonStyle(.bordered)
                    .padding(8)
                    .accessibilityIdentifier("harness.openApprovalProfile")
            } else if profileRespondingFixture {
                Button("Advance profile work", action: advanceProfileFixture).buttonStyle(.bordered)
            } else if liveActivityFixture {
                Button("Advance fixture work", action: advanceActivityFixture).buttonStyle(.bordered)
            } else if page == "conversation", ["returning", "coldReturn", "reader"].contains(UserDefaults.standard.string(forKey: "harnessScenario") ?? "") {
                HStack {
                    Button("Grow reply") { model.growReply() }
                    Button("Switch chat") { model.switchTranscript() }
                    if model.didFinishAway {
                        Button("Reconcile") { model.reconcileReturn(full: true) }
                    }
                }.buttonStyle(.bordered)
            } else {
                Picker("Page", selection: $page) {
                    Text("Cards").tag("cards")
                    Text("Activity").tag("activity")
                    Text("Delegation").tag("delegation")
                    Text("Recording").tag("recording")
                    Text("Chat").tag("conversation")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20).padding(.vertical, 8)
                .background(.bar)
                .accessibilityIdentifier("harness.page")
            }
        }
        .fullScreenCover(isPresented: $showApprovalProfile) {
            ProfileView(topInset: topSafeInset(), close: { showApprovalProfile = false },
                        onOpenApprovalChat: { showApprovalProfile = false })
        }
        .environment(\.themeColor, ChatTheme.sand.color)
        .environmentObject(model.presence)
        .environmentObject(model.connection)
        .environmentObject(model.chat)
        .environmentObject(connectorsStore)
        .environmentObject(usageStore)
        // Diagnostic only: compare actual SwiftUI and UIKit appearances.
        .onChange(of: fixtureColorScheme, initial: true) { _, value in
            guard page == "settings" else { return }
            let window = UIApplication.windowScene?.keyWindow
            let style = window?.traitCollection.userInterfaceStyle.rawValue ?? -1
            let override = window?.overrideUserInterfaceStyle.rawValue ?? -1
            Logger(subsystem: "Coco.NativeFixture", category: "appearance").notice(
                "settings swiftUI=\(String(describing: value), privacy: .public) window=\(style, privacy: .public) override=\(override, privacy: .public)")
        }
        .onAppear {
            if singleApprovalFixture {
                model.seedSingleApproval()
                // Consume the initial route once; dismissing the cover
                // must never reopen it when the underlying view appears.
                if page == "activity" {
                    page = "cards"
                    showApprovalProfile = true
                }
            }
            else if page == "recording" || page == "settings" || liveActivityFixture || profileRespondingFixture { }
            else if page == "header" { model.seedHeader() }
            else if page == "conversation" { model.seedConversation(UserDefaults.standard.string(forKey: "harnessScenario") ?? "static") }
            else if page == "questions" { model.seedQuestions() } else { Task { await model.seed() } }
        }
    }

    private var cards: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if UserDefaults.standard.string(forKey: "harnessScenario") == "singleApproval" {
                    section("Approval in chat", "req-approved")
                } else {
                    section("Pending: every option", "req-pending")
                    section("Awaiting the host's reply", "req-await")
                    section("Send failed", "req-fail")
                    section("Approved", "req-approved")
                    section("Denied", "req-denied")
                    section("Withdrawn by the host", "req-withdrawn")
                    section("Expired: nothing unblocked", "req-expired")
                    section("Simultaneous 1", "req-multi-1")
                    section("Simultaneous 2", "req-multi-2")
                    section("Simultaneous 3", "req-multi-3")
                }
                controls
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
        }
        .background(Color.groupedPage)
        .accessibilityIdentifier("harness.cards")
    }

    @ViewBuilder private func section(_ title: String, _ id: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let message = model.message(id), let request = message.request {
                RequestCard(message: message, request: request)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("harness.card.\(id)")
            } else {
                Text("Not loaded").foregroundStyle(.tertiary)
            }
        }
    }

    /// Controls for the stand-in host. They are not part of the cards.
    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Stand-in host").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Button("Release the held reply") { model.gateway.releaseHeld() }
            Toggle("Host refuses the failing card", isOn: Binding(get: { model.hostFailing }, set: { model.hostFailing = $0 }))
            Button("Host cancels simultaneous 2") { model.cancel(["req-multi-2"]) }
            Button("Host cancels all simultaneous") { model.cancel(["req-multi-1", "req-multi-2", "req-multi-3"]) }
            Text("cards: \(model.messages.count), seeded: \(model.seeded ? "yes" : "no")")
                .font(.system(.caption, design: .monospaced))
                .accessibilityIdentifier("harness.state")
            Text(model.calls.isEmpty ? "sent: none" : "sent:\n" + model.calls.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("harness.log")
        }
    }
}
/// The recording panel with a made-up voice, to look at it.
struct RecordingHarness: View {
    @State private var dictation = Dictation()
    @State private var text = "This is how Coco transcribes voice messages. It looks really nice and smooth."
    @Environment(\.themeColor) private var themeColor
    var body: some View {
        VStack {
            Spacer()
            RecordingPanel(dictation: dictation, text: text, onDiscard: {}, onStop: {}, onSend: {})
                .padding(.leading, 12).padding(.vertical, 6).padding(.trailing, 4)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 28))
                .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(Color.separator))
                .padding(.horizontal, 12).padding(.bottom, 60)
        }
        .background(Color.groupedPage)
        .task {
            dictation.previewRecording()
            var t = 0.0
            while !Task.isCancelled {
                // Speech-like: syllables around 4 Hz between -48 and -16 dB,
                // with a pause, and one shout.
                let syllable = abs(sin(t * 3.1)) * (0.6 + 0.4 * sin(t * 0.9))
                let quiet = t.truncatingRemainder(dividingBy: 9) > 7
                let shout = t.truncatingRemainder(dividingBy: 9) > 5 && t.truncatingRemainder(dividingBy: 9) < 5.6
                let db: Float = quiet ? -62 : (shout ? -12 : -50 + Float(syllable) * 32)
                dictation.meter.add(decibels: [db])
                t += WaveformMeter.slice
                try? await Task.sleep(for: .seconds(WaveformMeter.slice))
            }
        }
    }
}

// MARK: - The header page (checkpoint 4 evidence package, reply 20)
//
// HARNESS-GENERATED ONLY: renders the production TopChrome with a
// stand-in PresenceStore so the chat header pill can be captured at
// rest and during a scripted tool event, in dark and light.
// This is not a live-host observation.

extension HarnessModel {
    /// Rest: a configured, connected, idle store ("online").
    /// Working: simulated host events use the same status derivation
    /// as a real turn. The fixture never executes a command.
    func seedHeader() {
        guard !seeded else { return }
        seeded = true
        presence.applyServer(configured: true, state: .connected)
        presence.chatAttached = true
        if UserDefaults.standard.string(forKey: "harnessScenario") == "burst" {
            chat.handleEvent(["type": "message.start"])
            Task { @MainActor in
                for (i, command) in ["uptime", "pwd", "ls", "git status", "date"].enumerated() {
                    chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "burst-\(i)", "name": "terminal", "args": ["command": command]]])
                    try? await Task.sleep(for: .milliseconds(i == 3 ? 1550 : 150))
                }
            }
        }
        if UserDefaults.standard.string(forKey: "harnessScenario") == "working" {
            chat.handleEvent(["type": "message.start", "payload": ["turn_id": "harness-header"]])
            chat.handleEvent(["type": "tool.start", "payload": [
                "tool_id": "header-wait", "name": "terminal", "args": ["command": "sleep 15"]
            ]])
        }
    }
}

struct HeaderHarness: View {
    @ObservedObject var model: HarnessModel
    @Namespace private var profileNS
    @State private var showModelPicker = false
    @State private var showCompact = false
    @State private var transitionConversation = "Alpha"

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("chatMenu") {
            NavigationStack {
                header
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarBackground(.hidden, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            ConversationMenu(controlsAvailable: true, busy: false,
                                             changeModel: { showModelPicker = true },
                                             compact: { showCompact = true }, newChat: {})
                        }
                    }
            }
            .tint(.primary)
            .sheet(isPresented: $showModelPicker) {
                ConversationModelPicker(load: {
                    .init(providers: [
                        .init(slug: "anthropic", name: "Anthropic", models: ["anthropic/claude-opus-4-7"], aliases: nil),
                        .init(slug: "openai-codex", name: "OpenAI", models: ["gpt-5.5", "gpt-5.4-mini"], aliases: nil),
                    ], model: "anthropic/claude-opus-4-7", provider: "anthropic")
                }, select: { _, _, _ in .changed })
            }
            .confirmationDialog("Compact this conversation?", isPresented: $showCompact, titleVisibility: .visible) {
                Button("Compact Conversation") {}
            }
        } else {
            header
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            TopChrome(tab: .chat, profileNS: profileNS,
                      conversationID: ProcessInfo.processInfo.arguments.contains("headerTransition") ? transitionConversation : nil,
                      conversationTitle: transitionConversation,
                      onFeedOptions: {}, onAvatar: {}, onMenu: {})
            if ProcessInfo.processInfo.arguments.contains("headerTransition") {
                HStack {
                    Button("Open Alpha") { transitionConversation = "Alpha" }
                    Button("Open Beta") { transitionConversation = "Beta" }
                }
            }
            Spacer()
        }
        .background(Color.page)
        .accessibilityIdentifier("harness.header")
        .task {
            guard ProcessInfo.processInfo.arguments.contains("statusGlass") else { return }
            model.presence.liveStep = "Collecting my thoughts…"
            for label in ["Thinking", "Collecting my thoughts…", "Thinking"] {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                model.presence.liveStep = label
            }
        }
    }
}

// MARK: - Semantic Activity fixtures

extension HarnessModel {
    /// Offline records for the semantic Activity surfaces, built through
    /// the real reducer (`-harnessScenario semanticActivity`). Generated
    /// copy, where a fixture has it, is a scripted draft that passes the
    /// production validator against the fixture's own evidence; nothing
    /// here comes from a model.
    func seedSemanticActivity() {
        typealias Work = ActivityWork
        func result(_ name: String, failed: Bool) -> Work.Result {
            let payload: [String: Any] = ["name": name, "is_error": failed]
            return .decode(payload)
        }
        func run(_ id: UUID, _ calls: [(String, String, [String: Any], Bool?)], end: Work.Phase?) {
            presence.updateWork(id) { work in
                var sequence = 1
                for (callID, name, args, failed) in calls {
                    let operation = Work.operation(name: name, args: args)
                    work.reduce(.callStarted(callID, operation.label, operation: operation), sequence: sequence)
                    sequence += 1
                    if let failed {
                        work.reduce(.callFinished(callID, operation.label, result(name, failed: failed), wire: true,
                                                  operation: operation), sequence: sequence)
                        sequence += 1
                    }
                }
                if let end { work.reduce(.ending(end, userRow: nil), sequence: sequence) }
            }
        }
        func generate(_ id: UUID, _ draft: SemanticDraft) {
            guard let entry = presence.activity(id), let work = entry.work else { return }
            let brief = SemanticBrief.make(record: id, work: work, context: SemanticContext(),
                                           wantsTitle: false, currentTitle: entry.title)
            let accepted = SemanticValidator.validate(draft, brief: brief)
            guard accepted.hasCopy else { return }
            presence.updateWork(id) { work in
                var copy = SemanticActivity(provenance: .init(revision: brief.revision, purpose: brief.purpose,
                                                              execution: work.execution, generatedAt: Date(),
                                                              usedIntentCues: false))
                copy.subtitle = accepted.subtitle
                copy.summary = accepted.summary
                copy.highlights = accepted.highlights
                work.semantic = copy
            }
        }

        var order: [UUID] = []

        // Background monitoring: a launch, then eight status checks. One
        // failed and one never confirmed; the rest are confirmed and
        // collapse into one row of MAIN.
        let monitor = presence.newActivityWork(conversation: "fixture-semantic-monitor",
                                               prompt: "Monitor the nightly sync until it finishes",
                                               submission: nil, legacy: true)
        var monitorCalls: [(String, String, [String: Any], Bool?)] = [
            ("b1", "terminal", ["command": "nohup ./nightly-sync.sh", "background": true], false)]
        for index in 1...8 {
            let poll: [String: Any] = ["action": "poll", "session_id": "bg1"]
            monitorCalls.append(("p\(index)", "process_manage", poll, index == 7 ? true : index == 8 ? nil : false))
        }
        run(monitor, monitorCalls, end: .complete)
        order.append(monitor)

        // Model unavailable: deterministic copy only.
        let fallback = presence.newActivityWork(conversation: "fixture-semantic-fallback", prompt: "Check the backup status of the NAS",
                                                submission: nil, legacy: true)
        run(fallback, [("f1", "read_file", ["path": "/private/fixture/backup-status.json"], false)], end: .complete)
        order.append(fallback)

        // Long title and description, wrapping in the row.
        let long = presence.log(.task, title: "Reconcile the shared household budget with last month's bank export",
                                summary: "Matched most transactions to their categories, flagged the unexplained transfers for review and left the locked savings tab unchanged",
                                paragraph: "The savings tab was locked, so it was left as it was.")
        order.append(long)

        // Associated deliverables.
        let files = presence.newActivityWork(conversation: "fixture-semantic-files", prompt: "Write the quarterly expense report",
                                             submission: nil, legacy: true)
        run(files, [("d1", "read_file", ["path": "/private/fixture/receipts.csv"], false),
                    ("d2", "write_file", ["path": "/private/fixture/expense-report.md", "content": "Report"], false),
                    ("d3", "write_file", ["path": "/private/fixture/expense-summary.csv", "content": "a,b"], false)],
            end: .complete)
        order.append(files)

        // Delegated work with the agent's own reported result.
        let delegated = presence.newActivityWork(conversation: "fixture-semantic-delegated", prompt: "Have helpers check both release branches",
                                                 submission: nil, legacy: true)
        run(delegated, [("g1", "delegate_task", ["goal": "Build the release branch"], false),
                        ("g2", "delegate_task", ["goal": "Build the hotfix branch"], false)],
            end: .complete)
        presence.updateWork(delegated) { $0.reportedResult = "Both release branches build cleanly." }
        generate(delegated, SemanticDraft(
            subtitle: "Two helpers checked the release branches",
            summary: "Asked two helpers to check the release branches. The agent reported that both build cleanly.",
            highlights: [.init(text: "Both release branches build cleanly", basis: "reported")]))
        order.append(delegated)

        // A failed external action: the draft was written, the send failed.
        let mail = presence.newActivityWork(conversation: "fixture-semantic-mail", prompt: "Email Sam the meeting notes",
                                            submission: nil, legacy: true)
        run(mail, [("m1", "write_file", ["path": "/private/fixture/meeting-notes.md", "content": "Notes"], false),
                   ("m2", "mcp__gmail__send_email", ["to": "sam@example.com"], true)],
            end: .complete)
        // The draft leaves the failure out; the validator repairs it.
        generate(mail, SemanticDraft(subtitle: "Drafted the meeting notes email to Sam",
                                     summary: "Wrote the meeting notes for Sam as a draft email."))
        order.append(mail)

        // A completed multi-stage task with phases.
        let stages = presence.newActivityWork(conversation: "fixture-semantic-stages", prompt: "Fix the sidebar offset when the keyboard opens",
                                              submission: nil, legacy: true)
        presence.updateWork(stages) { work in
            work.reduce(.planUpdated([.init(content: "Find where the offset is computed", status: "completed"),
                                      .init(content: "Patch the layout", status: "completed"),
                                      .init(content: "Run the tests", status: "completed")]), sequence: 0)
        }
        run(stages, [("s1", "read_file", ["path": "/private/fixture/Sidebar.swift"], false),
                     ("s2", "search_files", ["pattern": "keyboardOffset"], false),
                     ("s3", "read_file", ["path": "/private/fixture/SidebarDepth.swift"], false),
                     ("s4", "patch", ["path": "/private/fixture/Sidebar.swift"], false),
                     ("s5", "patch", ["path": "/private/fixture/SidebarDepth.swift"], false),
                     ("s6", "terminal", ["command": "swift test"], false)],
            end: .complete)
        generate(stages, SemanticDraft(
            subtitle: "Traced the offset to the sidebar depth calculation and changed both views",
            summary: "Looked for where the sidebar offset is computed, changed the depth calculation in both sidebar views and ran the tests, which passed.",
            highlights: [.init(text: "The sidebar offset comes from the depth calculation", basis: "confirmed"),
                         .init(text: "The tests passed after the sidebar change", basis: "confirmed")]))
        order.append(stages)

        // Research still in progress.
        let research = presence.newActivityWork(conversation: "fixture-semantic-research", prompt: "Compare battery range across commuter e-bikes",
                                                submission: nil, legacy: true)
        run(research, [("r1", "web_search", ["query": "commuter e-bike battery range"], false),
                       ("r2", "web_extract", ["url": "https://example.com/e-bike-review"], nil)],
            end: nil)
        order.append(research)
        // Live work is listed for the conversation on screen.
        presence.shownConversation = "fixture-semantic-research"

        // Newest first: research at the top, the fallback record last.
        let base = Date()
        for (offset, id) in order.reversed().enumerated() {
            presence.update(id) { $0.date = base.addingTimeInterval(-Double(offset) * 300) }
        }
    }
}

#endif
