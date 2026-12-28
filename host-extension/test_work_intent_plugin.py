"""Unit tests for the Coco Work Intent Hermes Agent plugin.

The fake context mirrors how Hermes v1.1.1 (git 4f19896848) calls a plugin:
- ``on_tool_start`` gets tool_name, args, session_id, turn_id (the agent's own turn id), tool_call_id;
- the tool handler gets args plus session_id/task_id only (no turn id, no call id);
- ``pre_llm_call`` and ``post_llm_call`` fire once per turn with session_id and the same turn_id;
- ``post_llm_call`` fires only for an uninterrupted turn that produced a reply.
"""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import types

PLUGIN_DIR = Path(__file__).resolve().parent / "plugins" / "coco-work-intent"


def _load_plugin_module():
    pkg_name = "coco_work_intent_testpkg"
    pkg = types.ModuleType(pkg_name)
    pkg.__path__ = [str(PLUGIN_DIR)]
    sys.modules[pkg_name] = pkg
    spec = importlib.util.spec_from_file_location(
        f"{pkg_name}.tools", PLUGIN_DIR / "tools.py"
    )
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[f"{pkg_name}.tools"] = mod
    spec.loader.exec_module(mod)
    return mod


class _FakeContext:
    def __init__(self, with_hooks: bool = True) -> None:
        self.plugin_id = "coco-work-intent"
        self.tools: dict[str, dict] = {}
        self.hooks: dict[str, list] = {}
        self.prompt_sections: list[dict] = []
        self.emitted: list[tuple[str, str, dict]] = []
        self._with_hooks = with_hooks

    def __getattribute__(self, name: str):
        if name == "register_hook" and not object.__getattribute__(self, "_with_hooks"):
            raise AttributeError(name)
        return object.__getattribute__(self, name)

    def register_tool(self, **kwargs) -> None:
        self.tools[kwargs["name"]] = kwargs

    def register_hook(self, hook_name: str, callback, **_kwargs) -> None:
        self.hooks.setdefault(hook_name, []).append(callback)

    def register_system_prompt_section(self, section_id: str, content: str, **kwargs) -> None:
        self.prompt_sections.append({"id": section_id, "content": content, **kwargs})

    def emit_to_session(self, session_id: str, event: str, payload: dict) -> bool:
        self.emitted.append((session_id, event, payload))
        return True


class _Host:
    """Drives the registered callbacks the way the host does for one session."""

    def __init__(self, mod, ctx: _FakeContext, session: str = "sess_1") -> None:
        self.mod, self.ctx, self.session = mod, ctx, session
        self.turn = None
        self.calls = 0
        self.history: list[dict] = []

    def hook(self, name: str, **kwargs):
        for callback in self.ctx.hooks.get(name, []):
            callback(**kwargs)

    def begin(self, turn: str, user: str) -> None:
        self.turn = turn
        self.history = [{"role": "user", "content": user}]
        self.hook("pre_llm_call", session_id=self.session, turn_id=turn, user_message=user,
                  conversation_history=[], is_first_turn=False, model="m", platform="gui")

    def tool(self, name: str, args: dict, *, status: str = "ok") -> dict | None:
        self.calls += 1
        call_id = f"call_{self.calls}"
        self.hook("on_tool_start", tool_name=name, args=args, session_id=self.session, turn_id=self.turn,
                  tool_call_id=call_id, task_id=self.session, api_request_id="r", conversation_id="c")
        result = None
        if name == self.mod.TOOL_NAME:
            handler = self.ctx.tools[name]["handler"]
            result = json.loads(handler(args, session_id=self.session, task_id=self.session,
                                        conversation_id="c", user_task=None))
        self.hook("post_tool_call", tool_name=name, args=args, result="{}", session_id=self.session,
                  turn_id=self.turn, tool_call_id=call_id, status=status)
        self.history.append({"role": "assistant", "content": None, "tool_calls": [{"id": call_id}]})
        self.history.append({"role": "tool", "content": "{}"})
        return result

    def finish(self, reply: str, *, host_explanation: str | None = None) -> None:
        self.history.append({"role": "assistant", "content": reply})
        self.hook("post_llm_call", session_id=self.session, task_id=self.session, turn_id=self.turn,
                  user_message="", assistant_response=host_explanation or reply,
                  conversation_history=list(self.history), model="m", platform="gui")

    def payloads(self) -> list[dict]:
        return [p for (_s, _e, p) in self.ctx.emitted]


def _host(with_hooks: bool = True):
    mod = _load_plugin_module()
    ctx = _FakeContext(with_hooks=with_hooks)
    mod.register(ctx)
    return mod, ctx, _Host(mod, ctx)


def test_register_installs_tool_hooks_and_prompt_section():
    mod, ctx, _ = _host()
    assert "declare_work_intent" in ctx.tools
    for name in ("pre_llm_call", "on_tool_start", "post_tool_call", "post_llm_call"):
        assert name in ctx.hooks, name
    assert [s["id"] for s in ctx.prompt_sections] == ["coco_work_intent", "coco_task_list"]
    section = ctx.prompt_sections[0]
    assert section["id"] == "coco_work_intent"
    assert len(section["content"]) <= section["max_chars"]
    # The section must tell the model how to reach a deferred tool through the bridge.
    assert "tool_call(" in section["content"] and "declare_work_intent" in section["content"]
    assert ctx.tools["declare_work_intent"]["schema"]["parameters"]["required"] == []


def test_task_list_section_covers_the_whole_life_of_a_list():
    _, ctx, _ = _host()
    section = ctx.prompt_sections[1]
    text = section["content"]
    assert len(text) <= section["max_chars"]
    # Created with the first work, kept true, settled before the reply.
    for part in ("todo_list", "SAME batch", "`merge`: true", "id, content and status", "Before your final reply", "`cancelled`", "`merge`: false"):
        assert part in text, part
    # A worked bridge example made models call a directly listed tool through
    # the bridge, which Hermes rejects.
    assert "tool_call({" not in text


def test_full_work_turn_emits_started_progress_and_ended_with_reply_lead():
    mod, ctx, host = _host()
    host.begin("t1", "Can you look at the notes file and run a quick check for me?")
    assert host.tool("declare_work_intent", {"title": "Inspect disposable fixture", "phase": "Reading notes"}) == {"ok": True}
    host.tool("read_file", {"path": "/x/notes.txt"})
    assert host.tool("declare_work_intent", {"phase": "Running shell check"}) == {"ok": True}
    host.tool("terminal", {"command": "echo ok"})
    host.finish("Checked the fixture file and ran a shell check. I read notes.txt, which holds one line, "
                "and the check printed the marker.\n\n- notes.txt: one line")

    started, progress, ended = host.payloads()
    assert all(e == "work.intent" and s == "sess_1" for (s, e, _p) in ctx.emitted)
    assert started == {
        "work_id": "t1", "agent_turn_id": "t1", "title": "Inspect disposable fixture", "plan": [],
        "plan_revision": 1, "source": "plugin.work_intent", "stage": "started", "contract": 2,
        "phase": "Reading notes", "tool_call_id": "call_1",
    }
    assert progress["stage"] == "progress"
    assert progress["title"] == "Inspect disposable fixture"  # every frame carries the fixed title
    assert progress["phase"] == "Running shell check"
    assert progress["plan_revision"] == 2
    assert ended["stage"] == "ended"
    assert ended["plan_revision"] == 3
    assert "phase" not in ended
    assert ended["turn_status"] == "replied"
    assert ended["tools_used"] == 2 and ended["tools_failed"] == 0
    assert "chat_only" not in ended and "outcome" not in ended
    assert ended["result"] == "Checked the fixture file and ran a shell check"
    assert ended["result_source"] == "reply_lead"
    assert ended["summary"] == "I read notes.txt, which holds one line, and the check printed the marker."
    assert ended["summary_source"] == "reply_lead"
    assert "turn_id" not in started  # the agent turn id is not message.start.turn_id


def test_ordinary_chat_emits_nothing():
    mod, ctx, host = _host()
    host.begin("t1", "hi there")
    host.finish("Hello! What would you like to work on?")
    host.begin("t2", "what is 2+2?")
    host.tool("web_search", {"query": "2+2"})
    host.finish("It is 4.")
    assert ctx.emitted == []


def test_declaration_without_real_tools_is_marked_chat_only():
    mod, ctx, host = _host()
    host.begin("t1", "Explain how DNS works")
    host.tool("declare_work_intent", {"title": "Explain DNS basics", "phase": "Explaining DNS"})
    host.finish("DNS maps names to addresses.")
    ended = host.payloads()[-1]
    assert ended["stage"] == "ended" and ended["chat_only"] is True and ended["tools_used"] == 0


def test_explicit_agent_result_wins_and_failure_is_not_success():
    mod, ctx, host = _host()
    host.begin("t1", "Find the missing build.log")
    host.tool("declare_work_intent", {"title": "Find missing build log", "phase": "Searching for log"})
    host.tool("terminal", {"command": "ls build.log"}, status="error")
    out = host.tool("declare_work_intent", {"outcome": "failed", "result": "Could not find the build log.",
                                            "summary": "I looked for build.log in the working folder, but it is not there."})
    assert out == {"ok": True}
    host.finish("Nothing else to add.")
    frames = host.payloads()
    assert frames[1]["outcome"] == "failed" and frames[1]["result"] == "Could not find the build log"
    ended = frames[-1]
    assert ended["outcome"] == "failed"
    assert ended["result"] == "Could not find the build log" and ended["result_source"] == "agent"
    assert ended["summary_source"] == "agent"
    assert ended["tools_failed"] == 1


def test_host_written_exit_explanation_never_becomes_a_result():
    mod, ctx, host = _host()
    host.begin("t1", "Audit the logs")
    host.tool("declare_work_intent", {"title": "Audit server logs"})
    host.tool("read_file", {"path": "a.log"})
    host.finish("", host_explanation="Stopped after reaching the iteration limit. Send continue to resume.")
    ended = host.payloads()[-1]
    assert ended["stage"] == "ended"
    assert "result" not in ended and "summary" not in ended and "outcome" not in ended


def test_reply_without_past_tense_lead_gives_no_result():
    mod, ctx, host = _host()
    host.begin("t1", "Review the plan")
    host.tool("declare_work_intent", {"title": "Review project plan"})
    host.tool("read_file", {"path": "PLAN.md"})
    host.finish("Here's what I found:\n\n- item one")
    ended = host.payloads()[-1]
    assert "result" not in ended and "summary" not in ended


def test_title_is_fixed_for_the_turn_and_unchanged_phase_is_not_reemitted():
    mod, ctx, host = _host()
    host.begin("t1", "Check the calendar")
    host.tool("declare_work_intent", {"title": "Check calendar conflicts", "phase": "Reading calendar"})
    host.tool("declare_work_intent", {"title": "Something else entirely", "phase": "Reading calendar"})
    assert len(host.payloads()) == 1
    host.tool("declare_work_intent", {"title": "Something else entirely", "phase": "Comparing events"})
    assert host.payloads()[-1]["title"] == "Check calendar conflicts"


def test_title_echoing_the_user_message_is_refused_with_feedback():
    mod, ctx, host = _host()
    host.begin("t1", "Please check whether my iCloud connector works")
    out = host.tool("declare_work_intent", {"title": "Please check whether my iCloud connector works"})
    assert out["ok"] is False and "own" in out["error"]
    assert ctx.emitted == []
    assert host.tool("declare_work_intent", {"title": "Check iCloud connector"}) == {"ok": True}
    assert host.payloads()[0]["title"] == "Check iCloud connector"


def test_first_call_without_title_returns_error_and_emits_nothing():
    mod, ctx, host = _host()
    host.begin("t1", "do it")
    out = host.tool("declare_work_intent", {"phase": "Reading files"})
    assert out["ok"] is False and "title" in out["error"]
    assert ctx.emitted == []


def test_turns_and_sessions_are_isolated():
    mod, ctx, host = _host()
    other = _Host(mod, ctx, session="sess_2")
    host.begin("t1", "a")
    other.begin("u1", "b")
    host.tool("declare_work_intent", {"title": "Review session one"})
    other.tool("declare_work_intent", {"title": "Review session two"})
    host.finish("Reviewed session one.")
    sessions = [(s, p["title"], p["stage"]) for (s, _e, p) in ctx.emitted]
    assert sessions == [("sess_1", "Review session one", "started"), ("sess_2", "Review session two", "started"),
                        ("sess_1", "Review session one", "ended")]
    host.begin("t2", "next")
    host.finish("Done.")
    assert len(ctx.emitted) == 3  # the next turn declared nothing


def test_handler_applies_the_call_itself_when_hooks_are_unavailable():
    mod = _load_plugin_module()
    ctx = _FakeContext(with_hooks=False)
    mod.register(ctx)
    handler = ctx.tools["declare_work_intent"]["handler"]
    res = json.loads(handler({"title": "Audit logs", "plan": ["Read logs"]}, session_id="s1", task_id="s1"))
    assert res == {"ok": True, "emitted": True}
    assert ctx.emitted[0][2]["title"] == "Audit logs"
    assert ctx.emitted[0][2]["plan"] == [{"id": "p1", "text": "Read logs", "status": "pending"}]


def test_hook_and_handler_with_same_call_id_emit_once():
    mod, ctx, _ = _host()
    args = {
        "title": "  **Review Activity pipeline.**  ",
        "plan": [
            {"id": "p1", "text": "Inspect reducer", "status": "working"},
            {"text": "Run tests", "status": "todo"},
        ],
        "phase": "Step 1: inspecting reducer...",
    }
    ctx.hooks["on_tool_start"][0](tool_name="declare_work_intent", args=args, session_id="sess_1",
                                  turn_id="turn_abc", tool_call_id="call_1")
    raw = ctx.tools["declare_work_intent"]["handler"](args, session_id="sess_1", turn_id="turn_abc",
                                                      tool_call_id="call_1")
    assert json.loads(raw)["ok"] is True
    assert len(ctx.emitted) == 1
    payload = ctx.emitted[0][2]
    assert payload["title"] == "Review Activity pipeline"
    assert payload["phase"] == "Inspecting reducer"
    assert payload["plan"] == [
        {"id": "p1", "text": "Inspect reducer", "status": "in_progress"},
        {"id": "p2", "text": "Run tests", "status": "pending"},
    ]


def test_sanitizers():
    mod = _load_plugin_module()
    assert mod.sanitize_title("ab") is None
    assert mod.sanitize_title("   ...   ") is None
    long_title = ("Investigate and reconcile every single background execution state transition across all "
                  "iOS activity views and status pills")
    sanitized = mod.sanitize_title(long_title)
    assert sanitized is not None and 3 <= len(sanitized) <= 80
    assert not sanitized.endswith((".", "!", "?", ":"))
    assert mod.sanitize_phase("Phase 2 - reading GOAL.md") == "Reading GOAL.md"
    assert mod.sanitize_phase("2/5 Counting Swift files") == "Counting Swift files"
    assert mod.sanitize_phase("Reading every configuration file in the whole repository now") is None
    assert mod.sanitize_outcome("completed") == "done"
    assert mod.sanitize_outcome("maybe") is None
    plan = mod.sanitize_plan([{"id": "dup", "text": f"Step {i}"} for i in range(10)])
    assert len(plan) == 6 and len({item["id"] for item in plan}) == 6


def test_reply_lead_rules():
    mod = _load_plugin_module()
    assert mod.reply_lead("I checked the workspace; no Hermes project was found.") == (
        "Checked the workspace; no Hermes project was found", None)
    assert mod.reply_lead("Explained password storage and Tailscale. It works like this.")[0] == \
        "Explained password storage and Tailscale"
    assert mod.reply_lead("Sure, here it is.") == (None, None)
    assert mod.reply_lead("Need anything else?") == (None, None)
    assert mod.reply_lead("| a | b |\n|---|---|") == (None, None)
    assert mod.reply_lead("```\ncode\n```") == (None, None)
    assert mod.reply_lead("The answer is 4.") == (None, None)
    assert mod.reply_lead("Couldn't reach the server, so nothing changed.")[0] == \
        "Couldn't reach the server, so nothing changed"
    assert mod.reply_lead("Checked " + "very " * 40 + "long things.") == (None, None)
    assert mod.reply_lead("Nothing else to add.") == (None, None)
    assert mod.reply_lead("No, that is not possible.") == (None, None)


def test_payloads_hold_no_raw_tool_output_or_user_text():
    mod, ctx, host = _host()
    secret_user = "my password is hunter2, please check the vault entries"
    host.begin("t1", secret_user)
    host.tool("declare_work_intent", {"title": "Check vault entries", "phase": "Reading vault"})
    host.tool("terminal", {"command": "cat secret.txt"})
    host.finish("Checked the vault entries. Everything is in place.")
    blob = json.dumps(host.payloads())
    assert "hunter2" not in blob and "secret.txt" not in blob and "cat " not in blob


def test_plugin_yaml_manifest_fields():
    text = (PLUGIN_DIR / "plugin.yaml").read_text(encoding="utf-8")
    assert "name: coco-work-intent" in text
    assert "manifest_version: 2" in text
    assert "declare_work_intent" in text
    for hook in ("pre_llm_call", "on_tool_start", "post_tool_call", "post_llm_call"):
        assert f"  - {hook}" in text
