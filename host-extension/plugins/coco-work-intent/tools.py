"""Tool and hook registration for the Coco Work Intent Hermes plugin.

Everything here runs inside the agent's own turn. The plugin never calls a model: the goal title,
live phase, result and summary are words the agent itself wrote, either as ``declare_work_intent``
arguments or as the opening sentence of its visible final reply. Frames go only to the viewers of
the session that did the work (``ctx.emit_to_session``).

Wire event: ``plugin.coco-work-intent.work.intent``. The field contract is in README.md.
"""

from __future__ import annotations

from collections import OrderedDict, deque
from dataclasses import dataclass, field
import json
import logging
import re
import threading
import time
from typing import Any, Mapping, Optional

TOOL_NAME = "declare_work_intent"
EVENT_NAME = "work.intent"
EVENT_SOURCE = "plugin.work_intent"
CONTRACT_VERSION = 2

# Decisions only (ids, stages, counts); never titles, user text, tool arguments or replies.
logger = logging.getLogger(__name__)

MIN_TITLE_CHARS = 3
MAX_TITLE_CHARS = 80
MAX_PHASE_CHARS = 48
MAX_PHASE_WORDS = 6
MAX_PLAN_ITEMS = 6
MAX_PLAN_TEXT_CHARS = 140
MAX_RESULT_CHARS = 120
MAX_SUMMARY_CHARS = 320
_MAX_TRACKED_KEYS = 512
_HANDLED_WINDOW_S = 60.0
_BRIDGE_TOOLS = frozenset({"tool_call", "tool_search", "tool_describe"})

_ALLOWED_STATUSES = frozenset({"pending", "in_progress", "completed", "cancelled"})
_STATUS_ALIASES = {
    "todo": "pending",
    "open": "pending",
    "queued": "pending",
    "running": "in_progress",
    "active": "in_progress",
    "working": "in_progress",
    "done": "completed",
    "complete": "completed",
    "finished": "completed",
    "canceled": "cancelled",
    "skipped": "cancelled",
}
OUTCOMES = ("done", "partial", "failed")
_OUTCOME_ALIASES = {
    "completed": "done", "complete": "done", "success": "done", "succeeded": "done",
    "error": "failed", "failure": "failed", "blocked": "failed", "incomplete": "partial",
}

_TRAILING_PUNCT_RE = re.compile(r"[\s.!?\u2026:;,-]+$")
_WHITESPACE_RE = re.compile(r"\s+")
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
_MARKDOWN_EDGE_RE = re.compile(r"^[#*_`>\s]+|[`*_\s]+$")
_MARKDOWN_INLINE_RE = re.compile(r"(\*\*|__|`)")
_MARKDOWN_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]*\)")
# "Step 2:", "Phase 3 -", "2/5", "(1)", "1." prefixes: plan positions never belong in the pill (C8).
_PHASE_NUMBERING_RE = re.compile(
    r"^(?:(?:step|phase|stage|part|task)\s*\d+(?:\s*(?:of|/)\s*\d+)?|\d+\s*(?:of|/)\s*\d+|\(?\d+[.)])"
    r"\s*[:.)\-\u2013\u2014]?\s*",
    re.IGNORECASE,
)
_SENTENCE_SPLIT_RE = re.compile(r"(?<=[.!?])\s+(?=[A-Z0-9\"'\u201c(])")
_NON_PROSE_START = ("#", "|", "```", "~~~", "- ", "* ", "+ ", ">", "<")
_LIST_NUMBER_RE = re.compile(r"^\d+[.)]\s")

# Openers that mean the reply did not lead with a result line.
_NON_RESULT_OPENERS = frozenset({
    "sure", "okay", "ok", "here", "here's", "heres", "great", "hi", "hello", "hey", "yes", "absolutely",
    "certainly", "alright", "so", "well", "thanks", "thank", "let", "let's", "i'll", "i'm", "sorry",
    "good", "of", "as", "to", "please", "note",
})
_IRREGULAR_PAST = frozenset({
    "found", "ran", "read", "wrote", "made", "built", "set", "got", "sent", "put", "took", "saw", "did",
    "was", "were", "had", "kept", "left", "met", "paid", "sold", "told", "thought", "brought", "bought",
    "caught", "understood", "went", "came", "began", "chose", "drew", "drove", "fell", "felt", "forgot",
    "gave", "grew", "held", "knew", "led", "lost", "meant", "rang", "rose", "said", "sought", "shook",
    "shot", "shut", "sat", "spoke", "spent", "stood", "struck", "threw", "won", "split", "cut", "hit",
    "let", "quit", "spread", "rewrote", "redid", "reran", "rebuilt", "reset", "undid", "withdrew",
    "could", "couldn't", "couldnt", "unable",
})
# "-ed" words that are not past-tense verbs at the start of a sentence.
_ED_NON_VERBS = frozenset({"red", "bed", "need", "seed", "feed", "speed", "shed", "hundred", "indeed", "weed"})

SYSTEM_PROMPT_SECTION = (
    "Coco activity titles. When a request needs tool work (reading, searching, running, editing, "
    "browsing), put one `declare_work_intent` call in the SAME batch as your first real tool call. "
    "If it is not in your tool list, call it through the bridge, with no tool_describe needed: "
    "tool_call({\"calls\":[{\"name\":\"declare_work_intent\",\"arguments\":{\"title\":\"Check iCloud "
    "connector workspace\",\"phase\":\"Reading config\"}}]}). `title`: the goal in your own words, "
    "imperative, 3-5 words, never the user's sentence or a tool name. `phase`: what you are doing now, "
    "2-3 words starting with an -ing verb, no step numbers. When the phase changes, add a call with "
    "only `phase` next to your next real tool call. Never send it alone, and never for chat, follow-up "
    "questions or answers that need no tools. When the work is finished, open your final reply with "
    "one plain past-tense sentence giving what you did and the outcome, e.g. \"Checked the workspace; "
    "no Hermes project was found.\" Then continue the reply as usual. Report failures as failures."
)

TASK_LIST_SECTION = (
    "Task list. When a request holds three or more separate things to do, or is a long job with "
    "several distinct results, keep the list with `todo_list`. Put the first call in the SAME batch "
    "as your first real tool calls. Call it directly when it is in your tool list; only when it is "
    "not, call it through tool_call by name, with no tool_describe needed. It takes `todos`: "
    "[{\"id\":\"1\",\"content\":\"Fix order total\",\"status\":\"in_progress\"}, ...], the rest "
    "`pending`. One item per thing the user asked for, "
    "leaving nothing out, 2-6 words naming the result, no numbering. No list for questions, however "
    "many parts they have, a single fix or a quick look.\n"
    "Keep it true while you work: send only the changed items with `merge`: true, each with its "
    "id, content and status, next to your next tool call, as soon as a tool result shows an item "
    "is done. Do not save the ticks for the end. `completed` means you saw it work, not "
    "that you tried. If the user adds or drops something, change the list too.\n"
    "Before your final reply no item may be left pending or in_progress; put that last update beside "
    "your final check. What you could not do is `cancelled`, with the reason added to its content, "
    "e.g. \"Renew sync login (token file missing)\", and your reply says so plainly. A new request "
    "gets a new list with `merge`: false."
)

TOOL_SCHEMA: dict[str, Any] = {
    "name": TOOL_NAME,
    "description": (
        "Show the user what you are working on. Call it in the same batch as your first real tool call "
        "of a task, with `title` (the goal: imperative, 3-5 words, your own words) and `phase` (2-3 "
        "words, -ing). Later, add it beside another tool call with only `phase` when the phase changes. "
        "Never call it alone, and never for plain chat or answers that need no tools. Optional: if you "
        "already know how the work ended while making another tool call, add `outcome`, `result` and "
        "`summary`. It returns immediately and has no side effects."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "title": {
                "type": "string",
                "description": "Goal of the work, imperative, 3-5 words, e.g. 'Check iCloud connector workspace'. "
                               "Not the user's message, no tool names. Required on the first call of a task; "
                               "it then stays fixed.",
            },
            "phase": {
                "type": "string",
                "description": "What you are doing right now, 2-3 words starting with an -ing verb, "
                               "e.g. 'Reading GOAL.md', 'Counting Swift files'. No step numbers.",
            },
            "plan": {
                "type": "array",
                "maxItems": MAX_PLAN_ITEMS,
                "description": "Optional short plan (up to 6 items). Omit for simple work.",
                "items": {
                    "type": "object",
                    "properties": {
                        "id": {"type": "string", "description": "Stable short step id such as p1, p2."},
                        "text": {"type": "string", "description": "Concise user-facing step description."},
                        "status": {
                            "type": "string",
                            "enum": ["pending", "in_progress", "completed", "cancelled"],
                            "default": "pending",
                        },
                    },
                    "required": ["text"],
                },
            },
            "outcome": {
                "type": "string",
                "enum": list(OUTCOMES),
                "description": "Only when the work has already ended: done, partial or failed. "
                               "Never claim done for work that did not succeed.",
            },
            "result": {
                "type": "string",
                "description": "Only with outcome: one plain past-tense line, "
                               "e.g. 'Checked workspace; no Hermes project found'.",
            },
            "summary": {
                "type": "string",
                "description": "Only with outcome: one or two first-person sentences on what you found.",
            },
            "work_id": {
                "type": "string",
                "description": "Optional stable identifier for this work item; defaults to the current turn.",
            },
        },
        "required": [],
    },
}


# --------------------------------------------------------------------------- sanitizers


def _plain(raw: Any) -> Optional[str]:
    if not isinstance(raw, str):
        return None
    text = _CONTROL_RE.sub(" ", raw)
    text = _MARKDOWN_LINK_RE.sub(r"\1", text)
    text = _WHITESPACE_RE.sub(" ", text).strip()
    text = _MARKDOWN_EDGE_RE.sub("", text).strip()
    text = _MARKDOWN_INLINE_RE.sub("", text).strip()
    return text or None


def sanitize_title(raw: Any) -> Optional[str]:
    """Normalize a work title to 3..80 plain-text chars without trailing punctuation."""
    cleaned = _plain(raw)
    if cleaned is None:
        return None
    cleaned = _TRAILING_PUNCT_RE.sub("", cleaned).strip()
    if len(cleaned) > MAX_TITLE_CHARS:
        truncated = cleaned[:MAX_TITLE_CHARS].rsplit(" ", 1)[0].strip()
        cleaned = truncated if len(truncated) >= MIN_TITLE_CHARS else cleaned[:MAX_TITLE_CHARS].strip()
        cleaned = _TRAILING_PUNCT_RE.sub("", cleaned).strip()
    if len(cleaned) < MIN_TITLE_CHARS:
        return None
    return cleaned


def sanitize_phase(raw: Any) -> Optional[str]:
    """Normalize a short live phase: no numbering, no trailing punctuation, at most 6 words / 48 chars.

    A phase that is too long is dropped rather than cut: a cut phrase reads as nonsense in the pill."""
    cleaned = _plain(raw)
    if cleaned is None:
        return None
    cleaned = _PHASE_NUMBERING_RE.sub("", cleaned).strip()
    cleaned = _TRAILING_PUNCT_RE.sub("", cleaned).strip()
    if not cleaned:
        return None
    if len(cleaned.split(" ")) > MAX_PHASE_WORDS or len(cleaned) > MAX_PHASE_CHARS:
        return None
    return cleaned[0].upper() + cleaned[1:]


def sanitize_line(raw: Any, limit: int) -> Optional[str]:
    """One plain line within ``limit`` chars, trailing period removed; None when it does not fit."""
    cleaned = _plain(raw)
    if cleaned is None:
        return None
    cleaned = cleaned.rstrip(" .")
    if not cleaned or len(cleaned) > limit:
        return None
    return cleaned


def sanitize_summary(raw: Any) -> Optional[str]:
    """Plain prose up to 320 chars, cut only at a sentence end; None when no clean cut exists."""
    cleaned = _plain(raw)
    if cleaned is None:
        return None
    if len(cleaned) > MAX_SUMMARY_CHARS:
        cut = cleaned[:MAX_SUMMARY_CHARS]
        end = max(cut.rfind(". "), cut.rfind("! "), cut.rfind("? "))
        if end < 40:
            return None
        cleaned = cut[: end + 1]
    return cleaned


def sanitize_outcome(raw: Any) -> Optional[str]:
    if not isinstance(raw, str):
        return None
    value = raw.strip().lower()
    value = _OUTCOME_ALIASES.get(value, value)
    return value if value in OUTCOMES else None


def sanitize_plan(raw: Any) -> list[dict[str, str]]:
    """Normalize up to 6 plan items with deterministic ids and canonical statuses."""
    if not isinstance(raw, list):
        return []
    items: list[dict[str, str]] = []
    seen_ids: set[str] = set()
    for index, entry in enumerate(raw, start=1):
        if len(items) >= MAX_PLAN_ITEMS:
            break
        if isinstance(entry, str):
            text = _WHITESPACE_RE.sub(" ", entry).strip()
            item_id = f"p{index}"
            status = "pending"
        elif isinstance(entry, Mapping):
            raw_text = entry.get("text") or entry.get("content") or entry.get("title")
            if not isinstance(raw_text, str):
                continue
            text = _WHITESPACE_RE.sub(" ", raw_text).strip()
            raw_id = entry.get("id")
            item_id = raw_id.strip() if isinstance(raw_id, str) and raw_id.strip() else f"p{index}"
            raw_status = str(entry.get("status", "pending")).strip().lower()
            status = raw_status if raw_status in _ALLOWED_STATUSES else _STATUS_ALIASES.get(raw_status, "pending")
        else:
            continue
        if not text:
            continue
        if len(text) > MAX_PLAN_TEXT_CHARS:
            text = text[:MAX_PLAN_TEXT_CHARS].rstrip()
        if item_id in seen_ids:
            item_id = f"{item_id}_{index}"
        seen_ids.add(item_id)
        items.append({"id": item_id, "text": text, "status": status})
    return items


def _words(text: str) -> list[str]:
    return re.findall(r"[a-z0-9']+", text.lower())


def echoes_user_message(title: str, user_message: Optional[str]) -> bool:
    """True when the title is just the opening words of the user's own message (complaint C1)."""
    if not user_message:
        return False
    title_words = _words(title)
    if len(title_words) < 3:
        return False
    return _words(user_message)[: len(title_words)] == title_words


def _looks_past_tense(word: str) -> bool:
    w = word.lower().strip("\"'\u201c\u201d,;:")
    if w in _IRREGULAR_PAST:
        return True
    return len(w) > 4 and w.endswith("ed") and w not in _ED_NON_VERBS


def reply_lead(text: Any) -> tuple[Optional[str], Optional[str]]:
    """(result, summary) from the opening of the agent's visible final reply, or (None, None).

    The result is taken only when the reply opens with a short plain past-tense sentence, which the
    system prompt section asks for. Nothing is invented: the words are the agent's own. The summary
    is at most the next two sentences of the same opening paragraph."""
    if not isinstance(text, str):
        return None, None
    body = text.strip()
    if not body:
        return None, None
    paragraph = re.split(r"\n\s*\n", body, maxsplit=1)[0].strip()
    if paragraph.startswith(_NON_PROSE_START) or _LIST_NUMBER_RE.match(paragraph):
        return None, None
    lines = paragraph.splitlines()
    if len(lines) > 1 and any(line.lstrip().startswith(_NON_PROSE_START) for line in lines[1:]):
        paragraph = lines[0]
    paragraph = _plain(paragraph) or ""
    sentences = [s.strip() for s in _SENTENCE_SPLIT_RE.split(paragraph) if s.strip()]
    if not sentences:
        return None, None
    first = sentences[0]
    if first.endswith(("?", ":")) or len(first) > MAX_RESULT_CHARS + 1:
        return None, None
    tokens = first.split(" ")
    if len(tokens) < 3:
        return None, None
    opener = tokens[0].lower().strip(",.!")
    if tokens[0].endswith(",") or opener in _NON_RESULT_OPENERS:
        return None, None
    if opener in ("i", "we") and len(tokens) > 3 and _looks_past_tense(tokens[1]):
        first = tokens[1][0].upper() + tokens[1][1:] + " " + " ".join(tokens[2:])
    elif not _looks_past_tense(tokens[0]):
        return None, None
    result = sanitize_line(first, MAX_RESULT_CHARS)
    if result is None:
        return None, None
    summary = sanitize_summary(" ".join(sentences[1:3])) if len(sentences) > 1 else None
    return result, summary


# --------------------------------------------------------------------------- per-turn state


@dataclass
class _Turn:
    work_id: str
    agent_turn_id: Optional[str]
    title: Optional[str] = None
    phase: Optional[str] = None
    plan: list = field(default_factory=list)
    revision: int = 0
    tools_used: int = 0
    tools_failed: int = 0
    outcome: Optional[str] = None
    result: Optional[str] = None
    summary: Optional[str] = None
    ended: bool = False
    emitted_calls: dict = field(default_factory=dict)


class _IntentTracker:
    """Per (session, turn) work state, bounded; all mutation under one lock."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._turns: OrderedDict[tuple[str, str], _Turn] = OrderedDict()
        self._user_messages: OrderedDict[tuple[str, str], str] = OrderedDict()
        self._current_turn: OrderedDict[str, str] = OrderedDict()
        self._handled: OrderedDict[str, deque] = OrderedDict()

    @staticmethod
    def _bounded_put(store: OrderedDict, key: Any, value: Any) -> None:
        store[key] = value
        store.move_to_end(key)
        while len(store) > _MAX_TRACKED_KEYS:
            store.popitem(last=False)

    def note_user_message(self, session_id: str, turn_id: str, text: Any) -> None:
        """Remember the turn's id and the user's words (in memory only, never emitted)."""
        if not session_id or not turn_id:
            return
        with self._lock:
            self._bounded_put(self._current_turn, session_id, turn_id)
            if isinstance(text, str) and text.strip():
                self._bounded_put(self._user_messages, (session_id, turn_id), text[:400])

    def _resolve(self, session_id: str, turn_id: Optional[str]) -> str:
        return turn_id or self._current_turn.get(session_id) or "turn"

    def declare(
        self, args: Mapping[str, Any], *, session_id: str, turn_id: Optional[str], tool_call_id: Optional[str],
        from_hook: bool = False,
    ) -> tuple[Optional[dict], bool, Optional[str]]:
        """Apply one declare_work_intent call. Returns (payload, should_emit, error)."""
        with self._lock:
            payload, emit, error = self._declare_locked(args, session_id, turn_id, tool_call_id)
            if from_hook:
                queue = self._handled.get(session_id) or deque(maxlen=16)
                queue.append((time.monotonic(), error))
                self._bounded_put(self._handled, session_id, queue)
            return payload, emit, error

    def _declare_locked(self, args, session_id, turn_id, tool_call_id):
        raw_work_id = args.get("work_id")
        explicit_work_id = raw_work_id.strip()[:80] if isinstance(raw_work_id, str) and raw_work_id.strip() else None
        call_key = tool_call_id.strip() if isinstance(tool_call_id, str) and tool_call_id.strip() else None
        resolved = self._resolve(session_id, turn_id)
        key = (session_id, resolved)
        turn = self._turns.get(key)
        if turn is None:
            turn = _Turn(work_id=explicit_work_id or resolved,
                         agent_turn_id=resolved if resolved != "turn" else None)
            self._bounded_put(self._turns, key, turn)
        if call_key and call_key in turn.emitted_calls:
            return dict(turn.emitted_calls[call_key]), False, None
        if turn.ended:
            return None, False, "this work has already ended"
        title = sanitize_title(args.get("title"))
        if turn.title is None:
            if title is None:
                return None, False, (f"the first call needs a title: your own goal, imperative, 3-5 words "
                                     f"({MIN_TITLE_CHARS}-{MAX_TITLE_CHARS} characters)")
            if echoes_user_message(title, self._user_messages.get(key)):
                return None, False, "title must be your own 3-5 word goal, not the user's words"
            turn.title = title
            stage = "started"
        else:
            stage = "progress"  # the title is fixed for the turn; a different one is ignored (C3)
        changed = stage == "started"
        phase = sanitize_phase(args.get("phase"))
        if phase and phase != turn.phase:
            turn.phase, changed = phase, True
        if "plan" in args:
            plan = sanitize_plan(args.get("plan"))
            if plan != turn.plan:
                turn.plan, changed = plan, True
        outcome = sanitize_outcome(args.get("outcome"))
        if outcome:
            turn.outcome, changed = outcome, True
            turn.result = sanitize_line(args.get("result"), MAX_RESULT_CHARS) or turn.result
            turn.summary = sanitize_summary(args.get("summary")) or turn.summary
        if not changed:
            return None, False, None
        payload = self._payload(turn, stage)
        if outcome:
            payload["outcome"] = turn.outcome
            if turn.result:
                payload["result"], payload["result_source"] = turn.result, "agent"
            if turn.summary:
                payload["summary"], payload["summary_source"] = turn.summary, "agent"
        if call_key:
            payload["tool_call_id"] = call_key
            turn.emitted_calls[call_key] = dict(payload)
        return payload, True, None

    def take_handled(self, session_id: str) -> tuple[bool, Optional[str]]:
        """(found, error) for the oldest call on_tool_start already applied for this session."""
        with self._lock:
            queue = self._handled.get(session_id)
            now = time.monotonic()
            while queue:
                at, error = queue.popleft()
                if now - at <= _HANDLED_WINDOW_S:
                    return True, error
            return False, None

    def note_tool(self, session_id: str, turn_id: Optional[str], *, failed: bool) -> None:
        if not session_id:
            return
        with self._lock:
            turn = self._turns.get((session_id, self._resolve(session_id, turn_id)))
            if turn is None or turn.ended:
                return
            if failed:
                turn.tools_failed += 1
            else:
                turn.tools_used += 1

    def note_tool_before_declare(self, session_id: str, turn_id: Optional[str]) -> None:
        """Count a real tool that started before any declaration in this turn."""
        if not session_id:
            return
        with self._lock:
            resolved = self._resolve(session_id, turn_id)
            key = (session_id, resolved)
            turn = self._turns.get(key)
            if turn is None:
                turn = _Turn(work_id=resolved, agent_turn_id=resolved if resolved != "turn" else None)
                self._bounded_put(self._turns, key, turn)
            if not turn.ended:
                turn.tools_used += 1

    def end(self, session_id: str, turn_id: Optional[str], final_text: Any, model_authored: bool) -> Optional[dict]:
        """The closing frame for a turn that declared work, or None (no declaration: ordinary chat)."""
        if not session_id:
            return None
        with self._lock:
            turn = self._turns.get((session_id, self._resolve(session_id, turn_id)))
            if turn is None or turn.ended:
                return None
            turn.ended = True
            if turn.title is None:
                return None
            payload = self._payload(turn, "ended")
            payload.pop("phase", None)
            payload["turn_status"] = "replied"
            payload["tools_used"] = turn.tools_used
            payload["tools_failed"] = turn.tools_failed
            if turn.tools_used == 0:
                payload["chat_only"] = True
            if turn.outcome:
                payload["outcome"] = turn.outcome
            result, summary = turn.result, turn.summary
            result_source = summary_source = "agent"
            if model_authored and result is None:
                lead_result, lead_summary = reply_lead(final_text)
                if lead_result:
                    result, result_source = lead_result, "reply_lead"
                    if summary is None and lead_summary:
                        summary, summary_source = lead_summary, "reply_lead"
            if result:
                payload["result"], payload["result_source"] = result, result_source
            if summary:
                payload["summary"], payload["summary_source"] = summary, summary_source
            return payload

    @staticmethod
    def _payload(turn: _Turn, stage: str) -> dict:
        turn.revision += 1
        payload: dict[str, Any] = {
            "work_id": turn.work_id,
            "title": turn.title,
            "plan": list(turn.plan),
            "plan_revision": turn.revision,
            "source": EVENT_SOURCE,
            "stage": stage,
            "contract": CONTRACT_VERSION,
        }
        if turn.agent_turn_id:
            payload["agent_turn_id"] = turn.agent_turn_id
        if turn.phase:
            payload["phase"] = turn.phase
        return payload


def _emit_safe(ctx: Any, session_id: Optional[str], payload: dict[str, Any]) -> bool:
    if not session_id:
        return False
    emit = getattr(ctx, "emit_to_session", None)
    if not callable(emit):
        return False
    try:
        delivered = bool(emit(session_id, EVENT_NAME, payload))
    except Exception as exc:  # fail-open: a frame must never break the agent's turn
        logger.debug("coco-work-intent: emit failed stage=%s: %s", payload.get("stage"), exc)
        return False
    logger.debug("coco-work-intent: emitted stage=%s rev=%s delivered=%s", payload.get("stage"),
                 payload.get("plan_revision"), delivered)
    return delivered


def _text_of(content: Any) -> Optional[str]:
    if isinstance(content, list):
        content = "".join(p.get("text", "") for p in content if isinstance(p, Mapping))
    return content if isinstance(content, str) else None


def _last_assistant_text(history: Any) -> Optional[str]:
    """Content of the last model-written assistant message in this turn's history."""
    if not isinstance(history, list):
        return None
    for message in reversed(history):
        if not isinstance(message, Mapping):
            continue
        role = message.get("role")
        if role == "user":
            return None
        if role == "assistant":
            content = _text_of(message.get("content"))
            if content and content.strip():
                return content
    return None


def register(ctx: Any) -> None:
    """Register the declare_work_intent tool, its hooks and the system prompt section."""
    tracker = _IntentTracker()
    has_hooks = hasattr(ctx, "register_hook")

    def pre_llm_call(session_id: str = "", turn_id: str = "", user_message: Any = None, **_extra: Any) -> None:
        logger.debug("coco-work-intent: pre_llm_call turn=%s", turn_id)
        tracker.note_user_message(session_id, turn_id, _text_of(user_message))
        return None

    def on_tool_start(
        tool_name: Optional[str] = None,
        args: Optional[Mapping[str, Any]] = None,
        session_id: Optional[str] = None,
        turn_id: Optional[str] = None,
        tool_call_id: Optional[str] = None,
        **_extra: Any,
    ) -> None:
        if not session_id or not tool_name:
            return
        if tool_name != TOOL_NAME:
            if tool_name not in _BRIDGE_TOOLS:
                tracker.note_tool_before_declare(session_id, turn_id or None)
            return
        if not isinstance(args, Mapping):
            return
        payload, should_emit, _error = tracker.declare(
            args, session_id=session_id, turn_id=turn_id or None, tool_call_id=tool_call_id, from_hook=True,
        )
        logger.debug("coco-work-intent: declare turn=%s call=%s emit=%s refused=%s",
                     turn_id, tool_call_id, should_emit, _error is not None)
        if payload is not None and should_emit:
            _emit_safe(ctx, session_id, payload)

    def post_tool_call(tool_name: Optional[str] = None, session_id: Optional[str] = None,
                       turn_id: Optional[str] = None, status: Optional[str] = None, **_extra: Any) -> None:
        if tool_name and tool_name != TOOL_NAME and tool_name not in _BRIDGE_TOOLS and status == "error":
            tracker.note_tool(session_id or "", turn_id or None, failed=True)

    def post_llm_call(session_id: str = "", turn_id: str = "", assistant_response: Any = None,
                      conversation_history: Any = None, **_extra: Any) -> None:
        # Only a reply the model wrote may supply the result line; a host-written exit explanation
        # (empty reply, retries exhausted, iteration limit) differs from the last assistant message.
        authored = _last_assistant_text(conversation_history)
        model_authored = isinstance(assistant_response, str) and authored is not None \
            and authored.strip() == assistant_response.strip()
        payload = tracker.end(session_id, turn_id or None, assistant_response, model_authored)
        logger.debug("coco-work-intent: post_llm_call turn=%s model_authored=%s declared=%s",
                     turn_id, model_authored, payload is not None)
        if payload is not None:
            _emit_safe(ctx, session_id, payload)

    def handle_declare_work_intent(
        args: Mapping[str, Any],
        session_id: Optional[str] = None,
        turn_id: Optional[str] = None,
        tool_call_id: Optional[str] = None,
        task_id: Optional[str] = None,
        **_extra: Any,
    ) -> str:
        if not isinstance(args, Mapping):
            return json.dumps({"ok": False, "error": "arguments must be an object"})
        effective_session = session_id or task_id or ""
        # Hermes passes the handler neither the turn id nor the call id. on_tool_start, which has
        # both, already applied this call; the handler only reports that outcome to the model.
        if has_hooks and not tool_call_id:
            found, error = tracker.take_handled(effective_session)
            if found:
                return json.dumps({"ok": False, "error": error} if error else {"ok": True})
        payload, should_emit, error = tracker.declare(
            args, session_id=effective_session, turn_id=turn_id, tool_call_id=tool_call_id,
        )
        if error:
            return json.dumps({"ok": False, "error": error})
        emitted = _emit_safe(ctx, effective_session, payload) if (payload is not None and should_emit) else False
        return json.dumps({"ok": True, "emitted": emitted})

    ctx.register_tool(
        name=TOOL_NAME,
        toolset="work_intent",
        schema=TOOL_SCHEMA,
        handler=handle_declare_work_intent,
        description=TOOL_SCHEMA["description"],
    )
    if has_hooks:
        ctx.register_hook("pre_llm_call", pre_llm_call)
        ctx.register_hook("on_tool_start", on_tool_start)
        ctx.register_hook("post_tool_call", post_tool_call)
        ctx.register_hook("post_llm_call", post_llm_call)
    if hasattr(ctx, "register_system_prompt_section"):
        ctx.register_system_prompt_section(
            "coco_work_intent",
            SYSTEM_PROMPT_SECTION,
            position="after_memory",
            max_chars=1600,
        )
        ctx.register_system_prompt_section(
            "coco_task_list",
            TASK_LIST_SECTION,
            position="after_memory",
            max_chars=1900,
        )
