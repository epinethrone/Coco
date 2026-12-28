import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Hermes

/// Replays recorded, host-shaped sessions through the real app code (see
/// ActivityReplay/ActivityReplayRig.swift) inside the HermesTests host app and
/// renders the chat header pill, the Activity list, the Activity detail and a
/// step detail to PNG in light and dark.
///
/// Input: *.session.json from qa/activity-replay/convert_sessions.py.
/// The app is sandboxed on the Mac, so the run script stages input in the
/// app container's tmp folder (`<tmp>/coco-replay/in`) and collects
/// `<tmp>/coco-replay/out`; COCO_REPLAY_IN / COCO_REPLAY_OUT override both
/// (pass them as TEST_RUNNER_COCO_REPLAY_IN etc. to xcodebuild).
/// Without input the test replays the invented fixture bundled in source
/// (qa/activity-replay/fixtures is not bundled; the inline one below is).
@MainActor
@Suite(.serialized)
struct ActivityReplayRigTests {

    @Test func replayRecordedSessionsAndRender() async throws {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("coco-replay")
        var input = URL(fileURLWithPath: env["COCO_REPLAY_IN"] ?? base.appendingPathComponent("in").path)
        let output = URL(fileURLWithPath: env["COCO_REPLAY_OUT"] ?? base.appendingPathComponent("out").path)
        var options = ReplayOptions.fromEnvironment()
        if !fm.fileExists(atPath: input.path) {
            // Self-check on an invented two-tool turn, fast clock.
            input = base.appendingPathComponent("self-check")
            try fm.createDirectory(at: input, withIntermediateDirectories: true)
            try Self.selfCheckSession.write(to: input.appendingPathComponent("self-check.session.json"), atomically: true, encoding: .utf8)
            options.timeScale = 0.2
            options.settleMs = 500
            options.writer = env["COCO_REPLAY_WRITER"] ?? "silent"
        }
        print("ActivityReplay input=\(input.path) output=\(output.path)")
        let renderList = Set((env["COCO_REPLAY_RENDER"] ?? "first").split(separator: ",").map(String.init))
        var renderedFirst = false
        var shooters: [ObjectIdentifier: ReplaySnapshotter] = [:]
        var pillShot: Set<ObjectIdentifier> = []

        func wantsRender(_ runner: ActivityReplayRunner) -> Bool {
            if renderList.contains("none") { return false }
            if renderList.contains("all") || renderList.contains(runner.session.name) { return true }
            return renderList.contains("first") && !renderedFirst
        }

        let results = try await ActivityReplayDriver.runAll(input: input, output: output, options: options, configure: { runner in
            guard wantsRender(runner) else { return }
            renderedFirst = true
            let header = ReplayHeaderHost(conversation: runner.conversation)
                .environmentObject(runner.presence)
                .environment(\.themeColor, ChatTheme.sand.color)
            shooters[ObjectIdentifier(runner)] = ReplaySnapshotter(view: header, size: CGSize(width: 393, height: 160))
            let id = ObjectIdentifier(runner)
            let started = ContinuousClock.now
            runner.onFrame = { [weak runner] _, type in
                guard let runner, type == "tool.start", !pillShot.contains(id), let shooter = shooters[id],
                      ContinuousClock.now - started > .seconds(3) else { return }
                pillShot.insert(id)
                // Let the 200 ms pill transition finish before capturing.
                try? await Task.sleep(for: .milliseconds(300))
                let text = runner.presence.statusLine
                runner.recorder.note("RENDER", "pill captured while showing \(runner.recorder.quote(text))")
                await shooter.capture(.light, to: output.appendingPathComponent("\(runner.session.name)-pill-light.png"))
                await shooter.capture(.dark, to: output.appendingPathComponent("\(runner.session.name)-pill-dark.png"))
            }
        }, finished: { runner, _ in
            let id = ObjectIdentifier(runner)
            guard let header = shooters.removeValue(forKey: id) else { return }
            header.close()
            let size = CGSize(width: 393, height: 852)
            let list = ReplaySnapshotter(view: ProfileView(close: {})
                .environmentObject(runner.presence).environmentObject(runner.connection).environmentObject(runner.chat)
                .environment(\.themeColor, ChatTheme.sand.color), size: size)
            await list.capture(.light, to: output.appendingPathComponent("\(runner.session.name)-list-light.png"))
            await list.capture(.dark, to: output.appendingPathComponent("\(runner.session.name)-list-dark.png"))
            list.close()
            guard let entry = runner.presence.visibleActivities.first else { return }
            let detail = ReplaySnapshotter(view: NavigationStack { ActivityDetail(activityID: entry.id) }
                .environmentObject(runner.presence).environmentObject(runner.connection).environmentObject(runner.chat)
                .environment(\.themeColor, ChatTheme.sand.color), size: size)
            await detail.capture(.light, to: output.appendingPathComponent("\(runner.session.name)-detail-light.png"))
            await detail.capture(.dark, to: output.appendingPathComponent("\(runner.session.name)-detail-dark.png"))
            detail.close()
            guard let step = entry.steps.first(where: { $0.state == .failed }) ?? entry.steps.last else { return }
            let stepView = ReplaySnapshotter(view: NavigationStack { StepDetailView(activityID: entry.id, stepID: step.id) }
                .environmentObject(runner.presence).environmentObject(runner.connection).environmentObject(runner.chat)
                .environment(\.themeColor, ChatTheme.sand.color), size: size)
            await stepView.capture(.light, to: output.appendingPathComponent("\(runner.session.name)-step-light.png"))
            await stepView.capture(.dark, to: output.appendingPathComponent("\(runner.session.name)-step-dark.png"))
            stepView.close()
        })
        #expect(!results.isEmpty, "the rig must replay at least one session")
        for result in results {
            #expect(result.log.contains("FRAME"), "\(result.name): frames must reach the chat handler")
        }
    }

    /// Invented, generic self-check (no private data): one turn, two tools.
    static let selfCheckSession = """
    {"name": "self-check", "title": "invented self-check", "origin": "invented", "turns": [{"prompt": "Check the disk space and tell me how much is free", "label": "complete", "events": [
     {"t_ms": 12, "event": {"type": "session.info", "session_id": "s", "payload": {"running": false}}},
     {"t_ms": 28, "event": {"type": "message.start", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 1, "payload": {"turn_id": "t1"}}},
     {"t_ms": 31, "event": {"type": "session.info", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 2, "payload": {"running": true}}},
     {"t_ms": 1300, "event": {"type": "tool.generating", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 3, "payload": {"name": "terminal"}}},
     {"t_ms": 1330, "event": {"type": "tool.start", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 4, "payload": {"tool_id": "c1", "name": "terminal", "context": "df -h /", "args": {"command": "df -h /"}}}},
     {"t_ms": 1500, "event": {"type": "tool.complete", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 5, "payload": {"tool_id": "c1", "name": "terminal", "args": {"command": "df -h /"}, "is_error": false, "result": "{\\"output\\": \\"/dev/disk3s1 460Gi 400Gi 60Gi 87% /\\", \\"exit_code\\": 0, \\"error\\": null}", "duration_s": 0.17}}},
     {"t_ms": 4200, "event": {"type": "message.delta", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 6, "payload": {"text": "About 60 GB is free.", "turn_id": "t1", "segment": 0, "offset": 0}}},
     {"t_ms": 4260, "event": {"type": "message.complete", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 7, "payload": {"text": "About 60 GB is free.", "status": "complete", "outcome": "completed"}}},
     {"t_ms": 4262, "event": {"type": "session.info", "session_id": "s", "authority_epoch": 1, "execution_generation": 1, "admission_id": "adm-1", "seq": 8, "payload": {"running": false}}}
    ]}]}
    """
}

/// The chat header exactly as RootView builds it on the chat tab, with a
/// conversation shown so the portrait and the status pill are presented.
private struct ReplayHeaderHost: View {
    let conversation: String
    @Namespace private var profileNS
    var body: some View {
        VStack {
            TopChrome(tab: .chat, profileNS: profileNS, avatarSize: .large, conversationID: conversation,
                      conversationTitle: "Chat", onFeedOptions: {}, onAvatar: {}, onMenu: {})
            Spacer(minLength: 0)
        }
        .background(Color.page)
    }
}

/// Hosts a SwiftUI view in its own window of the test host app and captures
/// it with drawHierarchy, so system materials render as on screen.
@MainActor
final class ReplaySnapshotter {
    private let window: UIWindow

    init(view: some View, size: CGSize) {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.windowLevel = .alert + 1
        window.isHidden = false
    }

    func capture(_ style: UIUserInterfaceStyle, to url: URL) async {
        window.overrideUserInterfaceStyle = style
        try? await Task.sleep(for: .milliseconds(400))
        let bounds = window.bounds
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            _ = window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        try? image.pngData()?.write(to: url)
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
