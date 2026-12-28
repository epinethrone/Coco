#!/usr/bin/env python3
"""Convert recorded Hermes sessions into host-shaped gateway frames for the
Activity replay rig (HermesTests/ActivityReplay).

Inputs (one of):
  --db URI          a Hermes state.db, opened read-only (file:...?mode=ro)
  --export FILE     JSON {"sessions": [...], "messages": [...]} rows, for
                    example from `sqlite3 -json`
  --host-capture F  a real host capture (frames.jsonl: {t_ms, frame}); the
                    frames are passed through verbatim, only re-scoped

Output: one <name>.session.json per session in --out, the format read by
ActivityReplayRig.swift:
  {"name", "title", "source", "origin", "turns": [{"prompt", "label",
   "events": [{"t_ms": float, "event": {type, session_id, payload, ...}}]}]}

Frame shapes follow the real host capture of 17 Dec 2026 (hermes-gateway-v1):
session.info running=false right after admission and before message.start,
message.start, session.info running=true, agent.step, thinking.delta (host
spinner text, never model reasoning), tool.generating ~25-50 ms before
tool.start, tool.complete with the tool result string and duration_s,
message.delta, message.complete {status, outcome, text}, session.info
running=false. Mid-turn session.info frames carry no `running` key.

What the database cannot give back, and therefore is not emitted:
subagent.* child progress, tool.progress, approval/clarify requests,
todo.updated (unless a todo tool result carries the list), and real
token-level streaming. Timing comes from the stored message timestamps:
tool.complete lands at the tool row's timestamp, the next tool.start at the
next assistant row's timestamp. Everything here is private when it comes
from a real session: write it only under .private/.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import sys
from typing import Any

SPINNER = ["( ˘⌣˘)♡ pondering...", "ಠ_ಠ reflecting...", "( ͡° ͜ʖ ͡°) processing...",
           "(⌐■_■) contemplating...", "ᕦ(ò_óˇ)ᕤ working..."]


def slug(text: str, limit: int = 48) -> str:
    s = re.sub(r"[^A-Za-z0-9]+", "-", text or "session").strip("-").lower()
    return (s[:limit] or "session").strip("-")


def parse_json(value: Any) -> Any:
    if value is None or isinstance(value, (dict, list)):
        return value
    try:
        return json.loads(value)
    except Exception:
        return None


def as_seconds(value: Any) -> float | None:
    """Accept epoch seconds/milliseconds or an ISO string."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        v = float(value)
        return v / 1000.0 if v > 1e11 else v
    try:
        v = float(value)
        return v / 1000.0 if v > 1e11 else v
    except ValueError:
        pass
    from datetime import datetime
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def text_of(content: Any) -> str:
    """Message content can be a string or a list of OpenAI content parts."""
    if content is None:
        return ""
    if isinstance(content, str):
        parsed = parse_json(content) if content.startswith("[") else None
        if isinstance(parsed, list):
            content = parsed
        else:
            return content
    if isinstance(content, list):
        out = []
        for part in content:
            if isinstance(part, dict) and part.get("type") in ("text", "input_text", "output_text"):
                out.append(part.get("text") or "")
            elif isinstance(part, str):
                out.append(part)
        return "\n".join(out)
    return str(content)


def tool_calls_of(row: dict) -> list[dict]:
    calls = parse_json(row.get("tool_calls")) or []
    out = []
    for i, c in enumerate(calls if isinstance(calls, list) else []):
        if not isinstance(c, dict):
            continue
        fn = c.get("function") or {}
        name = fn.get("name") or c.get("name") or "tool"
        args = parse_json(fn.get("arguments")) if "arguments" in fn else c.get("args") or c.get("input")
        if not isinstance(args, dict):
            args = {"input": fn.get("arguments")} if fn.get("arguments") else {}
        out.append({"id": c.get("id") or c.get("call_id") or f"call_{row.get('id')}_{i}",
                    "name": name, "args": args})
    return out


def context_of(name: str, args: dict) -> str:
    for key in ("command", "path", "pattern", "query", "url", "goal", "action", "name"):
        v = args.get(key)
        if isinstance(v, str) and v:
            return v[:120]
    urls = args.get("urls")
    if isinstance(urls, list) and urls:
        return str(urls[0])[:120]
    return ""


def is_error_result(content: str) -> bool:
    """Inference: the host marks a call as an error when the tool raised or
    reported an error object. A non-zero exit code alone is left to the
    client (it reads exit_code from the result), as in the real capture."""
    obj = parse_json(content) if content.lstrip().startswith("{") else None
    if isinstance(obj, dict):
        err = obj.get("error")
        if err not in (None, "", False, 0):
            return True
        if obj.get("success") is False:
            return True
        return False
    low = content.strip().lower()
    return low.startswith("error") or low.startswith("traceback")


class Turn:
    def __init__(self, prompt: str, t0: float):
        self.prompt = prompt
        self.t0 = t0
        self.rows: list[dict] = []


def split_turns(messages: list[dict]) -> list[Turn]:
    turns: list[Turn] = []
    for row in messages:
        role = row.get("role")
        ts = as_seconds(row.get("timestamp"))
        if role == "user":
            text = text_of(row.get("content")).strip()
            if not text:
                continue
            turns.append(Turn(text, ts if ts is not None else (turns[-1].t0 + 1 if turns else 0)))
        elif turns and role in ("assistant", "tool"):
            turns[-1].rows.append(row)
    return turns


def emit_turn(turn: Turn, index: int, next_t0: float | None, stopped_hint: bool) -> dict:
    events: list[dict] = []
    seq = [0]
    gen = index + 1
    turn_id = f"turn-{gen}"
    admission = f"adm-{gen}"

    def ev(t: float, typ: str, payload: dict, scoped: bool = True):
        seq[0] += 1
        e = {"type": typ, "session_id": "replay-session", "payload": payload}
        if scoped:
            e.update({"authority_epoch": 1, "execution_generation": gen, "admission_id": admission,
                      "replay_epoch": "replay", "seq": seq[0]})
        events.append({"t_ms": round(max(0.0, t), 1), "event": e})

    ev(12.6, "session.info", {"pending": [{"admission_id": admission, "status": "queued", "sequence": gen}],
                              "running": False, "queue_held": False, "desktop_protocol": "hermes-gateway-v1",
                              "authority_epoch": 1, "revision": gen}, scoped=False)
    ev(27.6, "message.start", {"turn_id": turn_id})
    ev(30.7, "session.info", {"pending": [{"admission_id": admission, "status": "started"}], "running": True,
                              "desktop_protocol": "hermes-gateway-v1", "authority_epoch": 1,
                              "execution_generation": gen, "revision": gen})

    def rel(row) -> float | None:
        ts = as_seconds(row.get("timestamp"))
        return None if ts is None else (ts - turn.t0) * 1000.0

    cursor = 31.0
    iteration = 0
    segment = 0
    open_calls: dict[str, dict] = {}
    final_text = None
    final_at = None
    spin = 0
    for row in turn.rows:
        at = rel(row)
        if at is None or at < cursor:
            at = cursor + 50.0
        if row.get("role") == "assistant":
            iteration += 1
            calls = tool_calls_of(row)
            text = text_of(row.get("content")).strip()
            # The model generated this row between the previous event and its
            # stored timestamp: the step marker and spinner open that window.
            ev(cursor + 2, "agent.step", {"iteration": iteration})
            ev(cursor + 5, "thinking.delta", {"text": SPINNER[spin % len(SPINNER)]}); spin += 1
            reasoning = text_of(row.get("reasoning") or row.get("reasoning_content") or "").strip()
            if reasoning:
                ev(max(cursor + 6, at - 400), "reasoning.delta", {"text": reasoning[:4000]})
            if calls:
                if text:
                    ev(max(cursor + 7, at - 120), "message.delta",
                       {"text": text, "turn_id": turn_id, "segment": segment, "offset": 0})
                    segment += 1
                for j, call in enumerate(calls):
                    ev(at - 40 + j, "thinking.delta", {"text": ""})
                    ev(at - 30 + j, "tool.generating", {"name": call["name"]})
                for j, call in enumerate(calls):
                    payload = {"tool_id": call["id"], "name": call["name"], "context": context_of(call["name"], call["args"]),
                               "tool_call_id": call["id"], "tool_name": call["name"], "args": call["args"]}
                    ev(at + j * 2, "tool.start", payload)
                    open_calls[call["id"]] = {"payload": payload, "start": at + j * 2}
                cursor = at + len(calls) * 2
            else:
                if text:
                    final_text, final_at = text, at
                cursor = at
        elif row.get("role") == "tool":
            cid = row.get("tool_call_id")
            call = open_calls.pop(cid, None) if cid else None
            if call is None and open_calls:
                cid, call = next(iter(open_calls.items()))
                open_calls.pop(cid)
            if call is None:
                continue
            content = text_of(row.get("content"))
            payload = dict(call["payload"])
            payload.update({"is_error": is_error_result(content), "result": content[:20000],
                            "duration_s": round(max(0.0, (at - call["start"]) / 1000.0), 3),
                            "inline_diff": None, "image_path": None})
            ev(at, "tool.complete", payload)
            cursor = at
    stopped = stopped_hint or (final_text is None)
    end = (final_at if final_at is not None else cursor) + 1
    if final_text is None:
        # Inference: the user stopped the turn some time before the next
        # prompt (or the work simply never reported back). Place the stop
        # 2 s before the next prompt, bounded to 20 s after the last frame.
        nxt = (next_t0 - turn.t0) * 1000.0 if next_t0 is not None else None
        end = cursor + (min(20000.0, max(1000.0, nxt - 2000.0 - cursor)) if nxt else 5000.0)
    if final_text is not None:
        ev(end - 30, "thinking.delta", {"text": ""})
        ev(end - 25, "message.delta", {"text": final_text, "turn_id": turn_id, "segment": segment, "offset": 0})
    if stopped:
        # No final answer was stored before the next prompt (or ever): the
        # host's ending for an interrupted turn.
        ev(end + 40, "message.complete", {"text": final_text or "", "status": "interrupted",
                                         "outcome": "interrupted", "admission_id": admission})
    else:
        ev(end + 40, "message.complete", {"text": final_text, "content": final_text, "status": "complete",
                                         "outcome": "completed", "admission_id": admission})
    ev(end + 43, "session.info", {"pending": [], "running": False, "queue_held": False,
                                  "desktop_protocol": "hermes-gateway-v1", "authority_epoch": 1,
                                  "execution_generation": gen, "revision": gen + 1})
    return {"prompt": turn.prompt, "label": "stopped" if stopped else "complete", "admission_id": admission,
            "events": events}


def convert_session(meta: dict, messages: list[dict], max_turns: int | None, last_turns: bool) -> dict:
    messages = sorted(messages, key=lambda r: (as_seconds(r.get("timestamp")) or 0, r.get("id") or 0))
    turns = split_turns(messages)
    if max_turns:
        turns = turns[-max_turns:] if last_turns else turns[:max_turns]
    out = []
    for i, turn in enumerate(turns):
        nxt = turns[i + 1].t0 if i + 1 < len(turns) else None
        out.append(emit_turn(turn, i, nxt, stopped_hint=False))
    return {"name": slug(meta.get("title") or meta.get("id") or "session"), "title": meta.get("title") or "",
            "source": meta.get("source") or "", "origin": "state.db", "session_id": meta.get("id"),
            "turns": out}


def from_host_capture(path: str, prompt: str | None) -> dict:
    events = []
    text = prompt
    for line in open(path, encoding="utf-8"):
        rec = json.loads(line)
        frame = rec["frame"]
        if frame.get("method") != "event":
            continue
        params = frame["params"]
        if params.get("type") in ("gateway.ready", "notification.show"):
            continue
        if text is None and params.get("type") == "session.info":
            for p in (params.get("payload") or {}).get("pending") or []:
                text = text or p.get("text")
        if rec["t_ms"] < 0:
            continue
        events.append({"t_ms": rec["t_ms"], "event": params})
    return {"name": "host-capture-2026-12-17", "title": "host capture (disposable host)", "source": "gui",
            "origin": "host-capture", "turns": [{"prompt": text or "", "label": "complete", "events": events}]}


def from_host_capture_turns(path: str, name: str) -> dict:
    """A multi-turn host capture (for example coco-work-intent contract 2
    frames) split into one replay turn per message.start. Each turn's prompt
    is the pending text the host listed for that turn's admission. Plugin
    frames (plugin.*.work.intent) are kept verbatim."""
    prompts: dict[str, str] = {}
    turns: list[dict] = []
    current: dict | None = None
    t0 = 0.0
    for line in open(path, encoding="utf-8"):
        rec = json.loads(line)
        frame = rec["frame"]
        if frame.get("method") != "event":
            continue
        params = frame["params"]
        typ = params.get("type")
        if typ in ("gateway.ready", "notification.show"):
            continue
        if typ == "session.info":
            for p in (params.get("payload") or {}).get("pending") or []:
                if p.get("admission_id") and p.get("text"):
                    prompts.setdefault(p["admission_id"], p["text"])
        if rec["t_ms"] < 0:
            continue
        if typ == "message.start":
            current = {"admission": params.get("admission_id"), "events": []}
            turns.append(current)
            t0 = rec["t_ms"] - 30.0
        if current is None:
            continue
        current["events"].append({"t_ms": round(rec["t_ms"] - t0, 1), "event": params})
    out = []
    for turn in turns:
        complete = [e for e in turn["events"] if e["event"].get("type") == "message.complete"]
        status = (complete[-1]["event"].get("payload") or {}).get("status") if complete else None
        out.append({"prompt": prompts.get(turn["admission"], ""), "label": "stopped" if status == "interrupted" else "complete",
                    "admission_id": turn["admission"], "events": turn["events"]})
    return {"name": name, "title": "host capture (disposable host, multi-turn)", "source": "gui",
            "origin": "host-capture", "turns": out}


def load_db(uri: str):
    con = sqlite3.connect(uri, uri=True)
    con.row_factory = sqlite3.Row
    return con


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--db")
    ap.add_argument("--export")
    ap.add_argument("--host-capture")
    ap.add_argument("--prompt", help="prompt for --host-capture when not in the frames")
    ap.add_argument("--split-turns", action="store_true",
                    help="--host-capture: one replay turn per message.start (multi-turn captures, plugin frames)")
    ap.add_argument("--name", help="session name for --host-capture --split-turns")
    ap.add_argument("--out", required=False)
    ap.add_argument("--list", action="store_true", help="list candidate sessions and exit")
    ap.add_argument("--since", help="ISO date; sessions started on/after")
    ap.add_argument("--source", help="sessions.source filter, e.g. local")
    ap.add_argument("--ids", nargs="*", default=[])
    ap.add_argument("--titles", nargs="*", default=[], help="case-insensitive title substrings")
    ap.add_argument("--max-turns", type=int, default=3)
    ap.add_argument("--first-turns", action="store_true", help="take the first turns instead of the last")
    args = ap.parse_args()

    if args.host_capture and args.split_turns:
        doc = from_host_capture_turns(args.host_capture, args.name or "host-capture-turns")
        os.makedirs(args.out, exist_ok=True)
        path = os.path.join(args.out, doc["name"] + ".session.json")
        json.dump(doc, open(path, "w"), ensure_ascii=False, indent=1)
        print(path, len(doc["turns"]), "turns", sum(len(t["events"]) for t in doc["turns"]), "events")
        return 0

    if args.host_capture:
        doc = from_host_capture(args.host_capture, args.prompt)
        os.makedirs(args.out, exist_ok=True)
        path = os.path.join(args.out, doc["name"] + ".session.json")
        json.dump(doc, open(path, "w"), ensure_ascii=False, indent=1)
        print(path, len(doc["turns"][0]["events"]), "events")
        return 0

    if args.db:
        con = load_db(args.db)
        cols = [r[1] for r in con.execute("pragma table_info(messages)")]
        scols = [r[1] for r in con.execute("pragma table_info(sessions)")]
        sessions = [dict(r) for r in con.execute("select * from sessions")]
        fetch = lambda sid: [dict(r) for r in con.execute("select * from messages where session_id = ?", (sid,))]
    elif args.export:
        doc = json.load(open(args.export))
        sessions = doc["sessions"]
        allm = doc["messages"]
        cols = sorted({k for m in allm[:50] for k in m})
        scols = sorted({k for s in sessions[:50] for k in s})
        by = {}
        for m in allm:
            by.setdefault(m.get("session_id"), []).append(m)
        fetch = lambda sid: by.get(sid, [])
    else:
        ap.error("one of --db, --export or --host-capture is required")
        return 2
    print("messages columns:", cols, file=sys.stderr)
    print("sessions columns:", scols, file=sys.stderr)

    since = as_seconds(args.since) if args.since else None
    chosen = []
    for s in sessions:
        started = as_seconds(s.get("started_at"))
        if since and (started is None or started < since):
            continue
        if args.source and s.get("source") != args.source:
            continue
        if args.ids and s.get("id") not in args.ids:
            continue
        if args.titles and not any(t.lower() in (s.get("title") or "").lower() for t in args.titles):
            continue
        chosen.append(s)
    chosen.sort(key=lambda s: as_seconds(s.get("started_at")) or 0)
    if args.list:
        for s in chosen:
            n = len(fetch(s["id"]))
            print(f"{s['id']}\t{s.get('source')}\t{s.get('started_at')}\t{n} msgs\t{s.get('title')}")
        return 0
    if not args.out:
        ap.error("--out is required")
    os.makedirs(args.out, exist_ok=True)
    for s in chosen:
        doc = convert_session(s, fetch(s["id"]), args.max_turns, last_turns=not args.first_turns)
        if not doc["turns"]:
            continue
        path = os.path.join(args.out, doc["name"] + ".session.json")
        json.dump(doc, open(path, "w"), ensure_ascii=False, indent=1)
        print(path, len(doc["turns"]), "turns", sum(len(t["events"]) for t in doc["turns"]), "events")
    return 0


if __name__ == "__main__":
    sys.exit(main())
