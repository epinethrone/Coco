#!/usr/bin/env python3
"""Invented coco-work-intent contract 2 sessions for the Activity replay rig.

No private data: every prompt, path and reply below is made up. The frame
shapes follow the real disposable-host capture of 27 Dec 2026 (Hermes
v1.1.1, plugin contract 2): the declare_work_intent tool.start/complete pair,
then a plugin.coco-work-intent.work.intent frame in the same envelope
(authority_epoch, execution_generation, admission_id), and an `ended` frame
just before message.complete.

Usage: make_contract2_fixture.py <out dir>
"""
import json
import os
import sys

INTENT = "plugin.coco-work-intent.work.intent"


class Turn:
    def __init__(self, gen: int, prompt: str):
        self.gen, self.prompt, self.events, self.seq, self.t = gen, prompt, [], 0, 0.0
        self.admission = f"adm-c2-{gen}"
        self.revision = 0
        self.title = None

    def ev(self, dt: float, typ: str, payload: dict, scoped: bool = True):
        self.t += dt
        self.seq += 1
        e = {"type": typ, "session_id": "replay-session", "payload": payload}
        if scoped:
            e.update({"authority_epoch": 1, "execution_generation": self.gen, "admission_id": self.admission,
                      "replay_epoch": "replay", "seq": self.gen * 1000 + self.seq})
        self.events.append({"t_ms": round(self.t, 1), "event": e})

    def start(self):
        self.ev(12, "session.info", {"pending": [{"admission_id": self.admission, "status": "queued", "text": self.prompt}],
                                     "running": False, "desktop_protocol": "hermes-gateway-v1", "authority_epoch": 1}, scoped=False)
        self.ev(15, "message.start", {"turn_id": f"t-{self.gen}"})
        self.ev(3, "session.info", {"running": True, "desktop_protocol": "hermes-gateway-v1", "authority_epoch": 1,
                                    "execution_generation": self.gen})

    def intent(self, dt: float, stage: str, call: str | None, title: str | None = None, **fields):
        if title and not self.title:
            self.title = title
        self.revision += 1
        payload = {"work_id": f"agent-turn-{self.gen}", "title": self.title, "plan": [], "plan_revision": self.revision,
                   "source": "plugin.work_intent", "contract": 2, "stage": stage, "agent_turn_id": f"agent-turn-{self.gen}"}
        if call:
            payload["tool_call_id"] = call
        payload.update(fields)
        self.ev(dt, INTENT, payload)

    def declare(self, dt: float, call: str, args: dict, wrapped: bool = False, stage: str = "progress", **fields):
        name, a = ("tool_call", {"calls": [{"name": "declare_work_intent", "arguments": args}]}) if wrapped \
            else ("declare_work_intent", args)
        base = {"tool_id": call, "tool_call_id": call, "name": name, "tool_name": name, "context": "", "args": a}
        self.ev(dt, "tool.start", base)
        self.intent(1, stage, call, title=args.get("title"), **({"phase": args["phase"]} if "phase" in args else {}), **fields)
        self.ev(2, "tool.complete", dict(base, is_error=False, result='{"ok": true}'))

    def tool(self, dt: float, call: str, name: str, args: dict, result: dict, error: bool = False, run_ms: float = 400):
        base = {"tool_id": call, "tool_call_id": call, "name": name, "tool_name": name, "context": "", "args": args}
        self.ev(dt, "tool.generating", {"name": name})
        self.ev(10, "tool.start", base)
        self.ev(run_ms, "tool.complete", dict(base, is_error=error, result=json.dumps(result), duration_s=run_ms / 1000))

    def end(self, dt: float, text: str, status: str = "complete"):
        self.ev(dt, "message.delta", {"text": text, "turn_id": f"t-{self.gen}", "segment": 0, "offset": 0})
        self.ev(30, "message.complete", {"text": text, "status": status,
                                         "outcome": "completed" if status == "complete" else status})
        self.ev(3, "session.info", {"running": False, "desktop_protocol": "hermes-gateway-v1", "authority_epoch": 1,
                                    "execution_generation": self.gen})

    def doc(self):
        label = "stopped" if any(e["event"]["type"] == "message.complete" and e["event"]["payload"]["status"] == "interrupted"
                                 for e in self.events) else "complete"
        return {"prompt": self.prompt, "label": label, "admission_id": self.admission, "events": self.events}


def session(name: str, turns: list[Turn]) -> dict:
    return {"name": name, "title": name, "source": "gui", "origin": "invented-contract2", "turns": [t.doc() for t in turns]}


def build():
    out = []

    # 1. Agent says done, one real step failed: qualified, never plain Complete.
    t = Turn(1, "Clean up the old build folders in the sample project")
    t.start()
    t.declare(900, "c1", {"title": "Clean up old build folders", "phase": "Listing build folders"}, stage="started")
    t.tool(5, "c2", "terminal", {"command": "ls -d build-*"}, {"output": "build-old\nbuild-tmp", "exit_code": 0, "error": None})
    t.declare(700, "c3", {"phase": "Removing old folders"})
    t.tool(5, "c4", "terminal", {"command": "rm -r build-old"},
           {"output": "rm: build-old: Permission denied", "exit_code": 1, "error": None}, error=True)
    t.tool(600, "c5", "terminal", {"command": "rm -r build-tmp"}, {"output": "", "exit_code": 0, "error": None})
    t.intent(900, "ended", None, turn_status="replied", tools_used=3, tools_failed=1,
             result="Removed the build-tmp folder", result_source="reply_lead",
             summary="I removed build-tmp. build-old is protected, so I left it in place.", summary_source="reply_lead")
    t.end(20, "Removed the build-tmp folder. I removed build-tmp. build-old is protected, so I left it in place.")
    out.append(session("c2-done-with-a-failed-step", [t]))

    # 2. Declared work but no real tool: chat_only drops the entry.
    t = Turn(2, "Thanks, that is everything for today")
    t.start()
    t.declare(800, "d1", {"title": "Wrap up the conversation", "phase": "Replying"}, stage="started")
    t.tool(5, "d2", "tool_search", {"query": "notes"}, {"results": []})
    t.intent(600, "ended", None, turn_status="replied", tools_used=0, tools_failed=0, chat_only=True)
    t.end(20, "You're welcome. Have a good evening.")
    out.append(session("c2-chat-only", [t]))

    # 3. Stopped by the user after the agent declared its goal: Stopped, no ended frame.
    t = Turn(3, "Search the service logs for timeout errors from this week")
    t.start()
    t.declare(800, "s1", {"title": "Find timeout errors in logs", "phase": "Searching logs"}, stage="started")
    t.tool(5, "s2", "search_files", {"pattern": "timeout", "path": "logs"},
           {"matches": [{"path": "logs/api.log"}, {"path": "logs/worker.log"}], "total_count": 2})
    t.ev(10, "tool.start", {"tool_id": "s3", "tool_call_id": "s3", "name": "read_file", "tool_name": "read_file",
                            "context": "", "args": {"path": "logs/api.log"}})
    t.end(2500, "", status="interrupted")
    out.append(session("c2-stopped", [t]))

    # 4. Declaration wrapped in the tool_call bridge, web research, agent result.
    t = Turn(4, "Can you compare the battery range of the three commuter e-bikes on my list?")
    t.start()
    t.declare(900, "w1", {"title": "Compare e-bike battery range", "phase": "Searching the web"}, wrapped=True, stage="started")
    t.tool(5, "w2", "web_search", {"query": "commuter e-bike battery range 2026"}, {"results": [{"title": "a"}, {"title": "b"}]})
    t.tool(300, "w3", "web_extract", {"url": "https://example.com/ebike-review"}, {"content": "range table"})
    t.intent(900, "ended", None, turn_status="replied", tools_used=2, tools_failed=0, outcome="done",
             result="Compared battery range across three e-bikes", result_source="agent",
             summary="I checked two reviews. The second bike has the longest range; the first is the lightest.",
             summary_source="agent")
    t.end(20, "Compared battery range across three e-bikes. The second bike has the longest range.")
    out.append(session("c2-wrapped-declare-research", [t]))

    # 5. Agent admits failure while the host turn completes normally.
    t = Turn(5, "Find last night's deploy log and tell me what went wrong")
    t.start()
    t.declare(800, "f1", {"title": "Find last night's deploy log", "phase": "Looking for the log"}, stage="started")
    t.tool(5, "f2", "terminal", {"command": "ls deploy.log"},
           {"output": "ls: deploy.log: No such file or directory", "exit_code": 1, "error": None}, error=True)
    t.declare(500, "f3", {"outcome": "failed", "result": "Could not find last night's deploy log",
                          "summary": "I looked for deploy.log in the working folder, but it is not there."},
              result="Could not find last night's deploy log", outcome="failed",
              summary="I looked for deploy.log in the working folder, but it is not there.")
    t.intent(600, "ended", None, turn_status="replied", tools_used=1, tools_failed=1, outcome="failed",
             result="Could not find last night's deploy log", result_source="agent",
             summary="I looked for deploy.log in the working folder, but it is not there.", summary_source="agent")
    t.end(20, "Nothing else to add.")
    out.append(session("c2-agent-reports-failure", [t]))

    # 6. The first real tool lands before the declaration (a few hundred ms):
    # the agent's title takes over inside the grace, then never changes.
    t = Turn(6, "what is my disk usage on the data volume?")
    t.start()
    t.tool(900, "g1", "terminal", {"command": "du -sh /Volumes/Data/projects"}, {"output": "41G\t/Volumes/Data/projects", "exit_code": 0, "error": None})
    t.declare(300, "g2", {"title": "Check data volume disk usage", "phase": "Measuring folders"}, stage="started")
    t.intent(800, "ended", None, turn_status="replied", tools_used=1, tools_failed=0,
             result="Checked disk usage on the data volume", result_source="reply_lead",
             summary="The projects folder on the data volume uses 41 GB.", summary_source="reply_lead")
    t.end(20, "Checked disk usage on the data volume. The projects folder uses 41 GB.")
    out.append(session("c2-late-declaration", [t]))
    return out


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    os.makedirs(sys.argv[1], exist_ok=True)
    for doc in build():
        path = os.path.join(sys.argv[1], doc["name"] + ".session.json")
        json.dump(doc, open(path, "w"), ensure_ascii=False, indent=1)
        print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
