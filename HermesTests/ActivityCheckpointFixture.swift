import Foundation

// Only the lifecycle order, sequences and salted call IDs come from the capture.
// Arguments, results, intent and all other identities are synthetic.
enum ActivityCheckpointFixture {
    static let runtime = "checkpoint-chat"
    static let conversation = "checkpoint-conversation"
    static let intent = "Check system status"
    static let submission = "checkpoint-submission"

    private static let userRow = 101
    private static let finalRow = 117
    private static let answer = "The system checks finished. The expected failure was confirmed."
    private static let processID = "proc_checkpoint"
    private static let delegationID = "checkpoint-delegation"

    private struct Call {
        let id: String
        let arguments: String
        let result: String
        var name = "terminal"
        var isError = false

        var payload: [String: Any] {
            // Every argument literal below is a JSON object; a malformed edit should fail loudly.
            let args = try! JSONSerialization.jsonObject(with: Data(arguments.utf8)) as! [String: Any]
            return ["name": name, "tool_id": id, "tool_call_id": id, "args": args, "context": ""]
        }

        var historyCall: [String: Any] {
            ["id": id, "type": "function", "function": ["name": name, "arguments": arguments]]
        }
    }

    private static let disk = Call(id: "4e235448701090b4", arguments: #"{"command":"df -h"}"#,
                                   result: #"{"output":"20 GB free","exit_code":0,"error":null}"#)
    private static let uptime = Call(id: "96d66014510a6b9e", arguments: #"{"command":"uptime"}"#,
                                     result: #"{"output":"up 2 days","exit_code":0,"error":null}"#)
    private static let pause = Call(id: "1a95e69738351473", arguments: #"{"command":"sleep 20"}"#,
                                    result: #"{"output":"","exit_code":0,"error":null}"#)
    private static let hostname = Call(id: "fd229930fc8be9eb", arguments: #"{"command":"hostname"}"#,
                                       result: #"{"output":"checkpoint-host","exit_code":0,"error":null}"#)
    private static let failure = Call(id: "00c7e336930c9602", arguments: #"{"command":"false"}"#,
                                      result: #"{"output":"","exit_code":1,"error":null}"#, isError: true)
    private static let compound = Call(id: "a05e73ead31f196c", arguments: #"{"command":"uname -m && uptime"}"#,
                                       result: #"{"output":"arm64\nup 2 days","exit_code":0,"error":null}"#)
    private static let delegate = Call(id: "7a775fa246be3f7b",
                                       arguments: #"{"goal":"Summarize the check","context":"No tools needed","background":true}"#,
                                       result: #"{"success":true,"delegation_id":"\#(delegationID)"}"#, name: "delegate_task")
    private static let launch = Call(id: "8af4a26928dc9a54", arguments: #"{"command":"sleep 5","background":true}"#,
                                     result: #"{"output":"","exit_code":0,"error":null,"session_id":"\#(processID)"}"#)

    private static let calls = [disk, uptime, pause, hostname, failure, compound, delegate, launch]
    static let callIDs: [String] = calls.map(\.id)

    static let foreground: [[String: Any]] = [
        event(1, "session.info", ["running": false]),
        event(2, "message.start", ["turn_id": "checkpoint-turn"]),
        event(3, "session.info", ["running": true]),
        event(6, "session.info", ["tool_count": 34]),
        generating(56, disk), start(58, disk), complete(59, disk),
        generating(67, uptime), start(69, uptime), complete(70, uptime),
        generating(75, pause), start(77, pause),
    ]

    static let parked: [[String: Any]] = [
        complete(78, pause),
        generating(83, hostname), start(85, hostname), complete(86, hostname),
        generating(91, failure), start(93, failure), complete(94, failure),
        generating(103, compound), start(105, compound), complete(106, compound),
        generating(136, delegate), generating(137, launch), start(139, delegate),
        child(140, "spawn_requested"), child(141, "start"), complete(142, delegate),
        start(143, launch), complete(144, launch), child(176, "complete"),
        event(201, "session.info", ["running": true]),
        event(275, "session.info", ["tool_count": 34]),
        event(276, "message.complete", ["status": "complete", "text": answer, "persisted_turn": [
            "submission_id": submission, "user_row_id": NSNumber(value: userRow),
            "final_assistant_row_id": NSNumber(value: finalRow),
        ]]),
        event(277, "session.info", ["running": false]),
    ]

    // The later completion turn is a distinct, tool-free execution, not a ninth call.
    static let replay: [[String: Any]] = foreground + parked + [
        event(278, "message.start", ["turn_id": "checkpoint-follow-up"]),
        event(279, "session.info", ["running": true]),
        event(332, "session.info", ["tool_count": 34]),
        event(333, "message.complete", ["status": "complete", "text": "Background task finished.", "persisted_turn": [
            "submission_id": "checkpoint-follow-up-submission", "user_row_id": 118, "final_assistant_row_id": 119,
        ]]),
        event(334, "session.info", ["running": false]),
    ]

    // The launch receipt reports the launch's exit code, not the process's final code.
    static let processRoster: [[String: Any]] = [["session_id": processID, "status": "exited", "exit_code": 0]]

    static let history: [[String: Any]] = {
        var rows: [[String: Any]] = [["role": "user", "content": intent, "row_id": NSNumber(value: userRow)]]
        let batches = calls.dropLast(2).map { [$0] } + [Array(calls.suffix(2))]
        for batch in batches {
            rows.append(["role": "assistant", "content": "", "tool_calls": batch.map(\.historyCall)])
            for call in batch {
                rows.append(["role": "tool", "tool_call_id": call.id, "content": call.result])
            }
        }
        rows.append(["role": "assistant", "content": answer, "row_id": NSNumber(value: finalRow)])
        return rows
    }()

    private static func event(_ seq: Int, _ type: String, _ fields: [String: Any]) -> [String: Any] {
        var payload = fields
        var frame: [String: Any] = ["type": type, "seq": seq, "session_id": runtime, "replay_epoch": "checkpoint-replay"]
        if seq != 1 {
            frame["authority_epoch"] = 741
            let generation = seq >= 278 ? 2 : 1
            frame["admission_id"] = generation == 2 ? "checkpoint-follow-up-admission" : "checkpoint-admission"
            frame["execution_generation"] = generation
            if type == "session.info" { payload["execution_generation"] = generation }
        }
        frame["payload"] = payload
        return frame
    }

    private static func generating(_ seq: Int, _ call: Call) -> [String: Any] {
        event(seq, "tool.generating", ["name": call.name])
    }

    private static func start(_ seq: Int, _ call: Call) -> [String: Any] {
        event(seq, "tool.start", call.payload)
    }

    private static func complete(_ seq: Int, _ call: Call) -> [String: Any] {
        var payload = call.payload
        payload["result"] = call.result
        payload["is_error"] = call.isError
        return event(seq, "tool.complete", payload)
    }

    private static func child(_ seq: Int, _ kind: String) -> [String: Any] {
        var payload: [String: Any] = ["subagent_id": "checkpoint-child", "task_count": 1, "task_index": 0, "tool_count": 0]
        if kind != "spawn_requested" { payload["delegation_id"] = delegationID }
        if kind == "complete" { payload["status"] = "completed" }
        return event(seq, "subagent.\(kind)", payload)
    }
}
