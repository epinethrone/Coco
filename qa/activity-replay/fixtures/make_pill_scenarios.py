#!/usr/bin/env python3
"""Invented replay sessions for the chat status pill (no private data).

Each session exercises one pill rule through the production chat path when
replayed with run_cli.sh / run_app.sh:
  pill-plugin-phase       agent phase (plugin contract 2) vs client guesses,
                          bridged declare_work_intent hidden
  pill-gaps               the pause between calls, review line, its expiry
  pill-midturn-not-running  a mid-turn running:false followed by more work
  pill-lost-complete      running:false with no message.complete: must not stick
  pill-connectors         MCP connectors, the tool_call bridge, host labels

Usage: make_pill_scenarios.py <out dir>
Replay with COCO_REPLAY_MAX_GAP_MS=20000 COCO_REPLAY_SETTLE_MS=9000 so the
long pauses these sessions model are not capped.
"""
import json
import os
import sys


class Turn:
    def __init__(self, prompt, admission="adm-1", turn_id="turn-1"):
        self.prompt = prompt
        self.admission = admission
        self.turn_id = turn_id
        self.events = []
        self.seq = 1

    def add(self, t, kind, payload, envelope=True):
        self.seq += 1
        event = {"type": kind, "session_id": "replay-session", "payload": payload}
        if envelope:
            event.update({"authority_epoch": 1, "execution_generation": 1, "admission_id": self.admission,
                          "replay_epoch": "replay", "seq": self.seq})
        self.events.append({"t_ms": float(t), "event": event})

    def opening(self):
        self.add(10, "session.info", {"pending": [{"admission_id": self.admission, "status": "queued", "sequence": 1}],
                                      "running": False, "queue_held": False, "authority_epoch": 1, "revision": 1},
                 envelope=False)
        self.add(25, "message.start", {"turn_id": self.turn_id})
        self.add(30, "session.info", {"pending": [{"admission_id": self.admission, "status": "started"}],
                                      "running": True, "authority_epoch": 1, "execution_generation": 1, "revision": 1})

    def tool(self, t_start, t_end, call, name, args, result='{"exit_code": 0}', labels=None, error=False):
        start = {"tool_id": call, "tool_call_id": call, "name": name, "tool_name": name, "args": args}
        if labels:
            start["labels"] = labels
        self.add(t_start, "tool.start", start)
        if t_end is not None:
            done = dict(start)
            done.update({"is_error": error, "result": result})
            self.add(t_end, "tool.complete", done)

    def intent(self, t, phase, stage="progress", title="Fix the failing build", call="w0"):
        self.add(t, "plugin.coco-work-intent.work.intent",
                 {"work_id": "agent-turn-1", "title": title, "plan": [], "plan_revision": 1 if stage == "started" else 2,
                  "source": "plugin.work_intent", "phase": phase, "contract": 2, "stage": stage,
                  "agent_turn_id": "agent-turn-1", "tool_call_id": call})

    def reply(self, t, text, complete=True):
        self.add(t, "message.delta", {"text": text, "turn_id": self.turn_id, "segment": 0, "offset": 0})
        if complete:
            self.add(t + 60, "message.complete", {"text": text, "content": text, "status": "complete",
                                                  "outcome": "completed", "admission_id": self.admission})
        self.add(t + 65, "session.info", {"pending": [], "running": False, "queue_held": False, "authority_epoch": 1,
                                          "execution_generation": 1, "revision": 2})

    def as_json(self, label="complete"):
        return {"prompt": self.prompt, "label": label, "admission_id": self.admission, "events": self.events}


def session(name, title, turn, label="complete"):
    return {"name": name, "title": title, "source": "invented", "origin": "invented-pill",
            "session_id": "invented-" + name, "turns": [turn.as_json(label)]}


def plugin_phase():
    t = Turn("The build fails on main, can you find out why and fix it?")
    t.opening()
    # The agent declares its work through the bridge in the same batch as its first real call.
    t.tool(1000, 1010, "w0", "tool_call",
           {"calls": [{"name": "declare_work_intent",
                       "arguments": {"title": "Fix the failing build", "phase": "Checking build status"}}]})
    t.intent(1005, "Checking build status", stage="started")
    t.tool(1015, 4000, "c1", "terminal", {"command": "cd ~/Projects/app && xcodebuild -scheme App build 2>&1 | tail -40"},
           result='{"output": "error: no such module", "exit_code": 65}')
    # A later, clearly named call with no new phase: newer than the phase.
    t.tool(8000, 9000, "c2", "read_file", {"path": "/Users/someone/Projects/app/Package.swift"})
    # A new phase with its call in the same batch, a direct declaration this time.
    t.tool(13000, 13005, "w1", "declare_work_intent", {"phase": "Updating package dependencies"})
    t.intent(13004, "Updating package dependencies", call="w1")
    t.tool(13010, 15000, "c3", "patch", {"path": "/Users/someone/Projects/app/Package.swift", "old_string": "a", "new_string": "b"})
    # A plain command that names nothing specific: the phase stays.
    t.tool(19000, 20000, "c4", "terminal", {"command": "echo checking"})
    t.reply(24000, "Fixed: the package pin was stale; the build passes now.")
    return session("pill-plugin-phase", "Fix the failing build", t)


def gaps():
    t = Turn("Find free AI pro plan trials")
    t.opening()
    t.tool(2000, 4500, "g1", "web_search", {"query": "Copilot Pro free trial", "limit": 5})
    t.tool(9500, 11000, "g2", "web_extract", {"urls": ["https://www.example.com/copilot-pro-trial"]})
    t.tool(18000, 18500, "g3", "read_file", {"path": "/Users/someone/notes/GOAL.md"})
    # A long silence: the pause line must give way to Thinking rather than keep naming GOAL.md.
    t.tool(35000, 50000, "g4", "terminal", {"command": "sleep 15"})
    t.reply(53000, "Copilot Pro has a one month trial.")
    return session("pill-gaps", "Find free AI pro plan trials", t)


def midturn_not_running():
    t = Turn("Check the backup on the server")
    t.opening()
    t.tool(1500, 9000, "m1", "terminal", {"command": "ssh -o BatchMode=yes backup@10.0.0.20 'tail -n 50 /var/log/backup.log'"})
    # Defensive case: a running:false in the middle of a turn, then the turn carries on.
    t.add(4000, "session.info", {"pending": [], "running": False, "authority_epoch": 1, "execution_generation": 1,
                                 "revision": 2})
    t.add(6000, "tool.progress", {"tool_id": "m1", "message": "Reading backup log"})
    t.tool(12000, 14000, "m2", "read_file", {"path": "/Users/someone/notes/backup-plan.md"})
    t.reply(17000, "The last backup finished at 02:10.")
    return session("pill-midturn-not-running", "Check the backup", t)


def lost_complete():
    t = Turn("How big is the downloads folder?")
    t.opening()
    t.tool(1500, 3000, "l1", "terminal", {"command": "du -sh ~/Downloads"})
    # The reply streams, message.complete is lost, the host then says the session stopped.
    t.reply(5000, "About 12 GB.", complete=False)
    return session("pill-lost-complete", "Check the downloads folder", t, label="complete")


def connectors():
    t = Turn("Did Sam email me about the invoice?")
    t.opening()
    t.tool(1200, 1600, "k1", "tool_search", {"queries": ["mail search", "outlook messages"]})
    t.tool(4000, 6500, "k2", "mcp__icloud_ro__mail_search_messages", {"query": "Sam invoice", "limit": 10})
    t.tool(10000, 12500, "k3", "tool_call",
           {"calls": [{"name": "outlook__outlook_list_messages", "arguments": {"folder": "inbox", "limit": 20}}]})
    t.tool(16000, 17500, "k4", "mcp__icloud__list_events", {"days": "7"}, labels=[{"app": "iCloud", "action": "list"}])
    t.reply(21000, "Yes, Sam sent the invoice on Tuesday.")
    return session("pill-connectors", "Check mail from Sam", t)


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    for make in (plugin_phase, gaps, midturn_not_running, lost_complete, connectors):
        s = make()
        with open(os.path.join(out, s["name"] + ".session.json"), "w") as f:
            json.dump(s, f, indent=1)
        print(s["name"])


if __name__ == "__main__":
    main()
