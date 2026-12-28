#!/usr/bin/env python3
"""Generate the INVENTED session fixture (state.db export shape) used to
exercise the converter and the replay rig without private data. Every
prompt, command and result below is made up; timings are plausible gaps
(model think time 2-12 s, tool times from 0.1 s to 45 s).

usage: make_invented_fixture.py OUT.json
"""
import json
import sys

BASE = 1798700000.0  # 2026-12-20, arbitrary
sessions, messages = [], []
mid = [0]


def add(sid, role, t, content="", tool_calls=None, tool_call_id=None, tool_name=None):
    mid[0] += 1
    messages.append({"id": mid[0], "session_id": sid, "role": role, "content": content,
                     "tool_calls": json.dumps(tool_calls) if tool_calls else None,
                     "tool_call_id": tool_call_id, "tool_name": tool_name, "timestamp": t})


def call(cid, name, **args):
    return {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}


def term(out, code=0, err=None):
    return json.dumps({"output": out, "exit_code": code, "error": err})


def session(n, title, turns):
    sid = f"invented-{n:02d}"
    sessions.append({"id": sid, "source": "local", "title": title, "started_at": BASE + n * 3600})
    t = BASE + n * 3600
    for turn in turns:
        t += turn.get("gap", 5)
        add(sid, "user", t, turn["prompt"])
        for step in turn["steps"]:
            t += step.get("think", 4)
            if step.get("final") is not None:
                add(sid, "assistant", t, step["final"])
                continue
            calls = step["calls"]
            add(sid, "assistant", t, step.get("say", ""), tool_calls=[c for c, _, _ in calls])
            for c, result, dur in calls:
                t += dur
                if result is None:
                    continue  # never completed (stopped)
                add(sid, "tool", t, result, tool_call_id=c["id"], tool_name=c["function"]["name"])


session(1, "Determine mac architecture", [{"prompt": "what architecture is this mac?", "steps": [
    {"think": 3, "calls": [(call("c1", "terminal", command="uname -m"), term("arm64"), 0.2)]},
    {"think": 2.5, "final": "This Mac is Apple silicon (arm64)."}]}])

session(2, "Merge prs with no change requests and approved", [{"prompt": "Merge prs with no change requests and approved", "steps": [
    {"think": 4, "calls": [(call("c1", "terminal", command="gh pr list --json number,title,reviewDecision"),
                            term('[{"number":12,"title":"Tidy logging","reviewDecision":"APPROVED"},{"number":15,"title":"Speed up sync","reviewDecision":"APPROVED"},{"number":16,"title":"WIP","reviewDecision":"CHANGES_REQUESTED"}]'), 1.4)]},
    {"think": 6, "say": "Two PRs are approved without change requests. Merging them now.",
     "calls": [(call("c2", "terminal", command="gh pr merge 12 --squash"), term("Merged pull request #12"), 3.1)]},
    {"think": 3, "calls": [(call("c3", "terminal", command="gh pr merge 15 --squash"),
                            term("X Pull request #15 is not mergeable: the merge commit cannot be cleanly created.", 1), 2.2)]},
    {"think": 5, "final": "I merged #12. #15 could not be merged because it has conflicts with main; #16 still has change requests."}]}])

session(3, "Fix launcher not starting", [{"prompt": "The launcher doesn't start the helper anymore. Find out why and fix it, then run the tests.", "steps": [
    {"think": 5, "say": "Let me look at the launcher script first.",
     "calls": [(call("c1", "search_files", pattern="helper", path="scripts"),
                json.dumps({"matches": [{"path": "scripts/launch.sh", "line": 14}, {"path": "scripts/env.sh", "line": 3}], "total_count": 2}), 0.3)]},
    {"think": 4, "calls": [(call("c2", "read_file", path="scripts/launch.sh"),
                            json.dumps({"content": "1|#!/bin/sh\n14|exec \"$HELPER_PATH\" --serve", "total_lines": 40}), 0.1)]},
    {"think": 7, "calls": [(call("c3", "read_file", path="scripts/env.sh"),
                            json.dumps({"content": "3|export HELPER=/opt/helper/bin/helper", "total_lines": 12}), 0.1)]},
    {"think": 9, "say": "The script reads HELPER_PATH but env.sh exports HELPER. Fixing the name.",
     "calls": [(call("c4", "patch", path="scripts/env.sh", old_string="export HELPER=", new_string="export HELPER_PATH="),
                json.dumps({"success": True, "diff": "-export HELPER=\n+export HELPER_PATH="}), 0.2)]},
    {"think": 3, "calls": [(call("c5", "terminal", command="./scripts/test.sh"), term("12 passed in 4.1s"), 6.5)]},
    {"think": 4, "final": "The launcher looked for HELPER_PATH but the environment file exported HELPER. I renamed the variable in scripts/env.sh and all 12 tests pass."}]}])

session(4, "Restore deleted file from git", [{"prompt": "I deleted notes/plan.md by accident yesterday, can you get it back?", "steps": [
    {"think": 4, "calls": [(call("c1", "terminal", command="git log --diff-filter=D --oneline -- notes/plan.md"), term("a1b2c3d Remove old notes"), 0.4)]},
    {"think": 3, "calls": [(call("c2", "terminal", command="git checkout a1b2c3d^ -- notes/plan.md"), term(""), 0.3)]},
    {"think": 3, "final": "I restored notes/plan.md from the commit before it was deleted (a1b2c3d)."}]}])

session(5, "TCP versus UDP", [{"prompt": "What's the difference between TCP and UDP, in two sentences?", "steps": [
    {"think": 6, "final": "TCP sets up a connection and guarantees ordered, complete delivery. UDP just sends packets with no guarantees, which makes it faster and lighter."}]}])

session(6, "Nightly backup watch", [
    {"prompt": "Start the nightly backup in the background and keep an eye on it", "steps": [
        {"think": 4, "calls": [(call("c1", "terminal", command="./backup.sh --nightly", background=True),
                                json.dumps({"output": "Background process started", "session_id": "proc_1", "exit_code": 0}), 0.6)]},
        {"think": 12, "calls": [(call("c2", "process_manage", action="poll", session_id="proc_1"),
                                 json.dumps({"status": "running", "output": "copied 1200/5000 files"}), 0.2)]},
        {"think": 3, "final": "The backup is running in the background; it has copied 1,200 of 5,000 files so far."}]},
    {"gap": 40, "prompt": "is the backup still running?", "steps": [
        {"think": 3, "calls": [(call("c3", "process_manage", action="poll", session_id="proc_1"),
                                json.dumps({"status": "running", "output": "copied 3900/5000 files"}), 0.2)]},
        {"think": 2, "final": "Yes, it is still running: 3,900 of 5,000 files copied."}]}])

session(7, "Compare router models", [{"prompt": "Have an assistant compare the three router models I shortlisted and summarise the differences", "steps": [
    {"think": 5, "calls": [(call("c1", "delegate_task", goal="Compare the three shortlisted router models", context="models in routers.md"),
                            json.dumps({"results": [{"status": "completed", "summary": "Model B has the best range; Model C is cheapest; Model A has the most ports."}]}), 45.0)]},
    {"think": 6, "final": "The assistant compared them: Model B has the best range, Model C is the cheapest, and Model A has the most ports."}]}])

session(8, "Large files scan", [
    {"prompt": "Scan my whole home folder for files over 1 GB", "steps": [
        {"think": 4, "calls": [(call("c1", "terminal", command="find ~ -size +1G -type f"), None, 30.0)]}]},
    {"gap": 30, "prompt": "never mind, just check Downloads", "steps": [
        {"think": 3, "calls": [(call("c2", "terminal", command="du -sh ~/Downloads/* | sort -h | tail -5"),
                                term("1.2G\tinstaller.dmg\n2.8G\tvideo.mov"), 2.0)]},
        {"think": 3, "final": "The largest items in Downloads are video.mov (2.8 GB) and installer.dmg (1.2 GB)."}]}])

session(9, "Find free AI pro trials", [{"prompt": "Find free trial offers for AI pro plans", "steps": [
    {"think": 4, "calls": [(call("c1", "web_search", query="AI pro plan free trial 2026"),
                            json.dumps({"data": {"web": [{"url": "https://example.com/a", "title": "Plan A trial"}, {"url": "https://example.com/b", "title": "Plan B trial"}]}}), 1.8)]},
    {"think": 5, "calls": [(call("c2", "web_extract", urls=["https://example.com/a"]), json.dumps({"results": [{"url": "https://example.com/a", "content": "Plan A: 1 month free"}]}), 3.0),
                           (call("c3", "web_extract", urls=["https://example.com/b"]), json.dumps({"results": [{"url": "https://example.com/b", "content": "Plan B: 7 days free"}]}), 2.0)]},
    {"think": 6, "final": "Plan A offers one month free and Plan B offers seven days."}]}])

session(10, "Why the build fails", [{"prompt": "Check why the build fails", "steps": [
    {"think": 4, "calls": [(call("c1", "terminal", command="xcodebuild -scheme App build"),
                            term("error: no such module 'Charts'\n** BUILD FAILED **", 65), 38.0)]},
    {"think": 6, "calls": [(call("c2", "read_file", path="Package.resolved"), json.dumps({"content": "1|{ \"pins\": [] }", "total_lines": 1}), 0.1)]},
    {"think": 5, "final": "The build fails because the Charts package is not resolved: Package.resolved has no pins. Resolving packages should fix it."}]}])

json.dump({"sessions": sessions, "messages": messages}, open(sys.argv[1], "w"), indent=1)
print(len(sessions), "sessions", len(messages), "messages")
