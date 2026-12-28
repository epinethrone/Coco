// macOS fallback entry point for the Activity replay rig. Built by
// qa/activity-replay/run_cli.sh together with the UNMODIFIED Foundation-only
// app sources (HermesChat, PresenceStore, ActivityWork, WorkNarration,
// SemanticActivity, LiveStatus, ...). Not the iOS app: no SwiftUI views, no
// UIKit, no app lifecycle. See qa/activity-replay/README.md.
import Foundation

@main
struct ActivityReplayCLI {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            print("usage: activity-replay <input dir with *.session.json> <output dir>")
            exit(2)
        }
        let input = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2])
        let options = ReplayOptions.fromEnvironment()
        do {
            let results = try await ActivityReplayDriver.runAll(input: input, output: output, options: options)
            print("replayed \(results.count) sessions -> \(output.path)")
        } catch {
            print("replay failed: \(error)")
            exit(1)
        }
    }
}
