"""Generic, grant-gated, read-only MCP collectors for Feed evidence.

One framework for every personal source family (mail, calendar,
reminders, messages, contacts, notes, home, projects, health). Nothing
here knows an owner, an account, an address or a topic: a source exists
only when the host admin created a grant for it (adapter
``mcp-readonly``, a named provider, the family's root kind bound), and
the caller re-checks that grant before every fetch through the injected
``authorize`` callable. Ungranted means the transport is never called.

Transport is injected: ``transport(provider, tool, arguments) -> payload``
where payload is a mapping/list of plain records as the provider's MCP
read tool returned them. Production binding (host config, not code):
map each provider/kind to that server's actual read-tool name, e.g.
``PERSONAL_PROVIDER`` (mail/calendar/reminders/contacts/notes/messages),
``outlook-mcp`` (mail/calendar), ``home-assistant-mcp`` (home), a
kanban/projects/cron metadata server (projects) and a health-export
reader (health). A binding is accepted only if every tool name passes
the read-only construction below: it must carry a read verb and no
write verb, so send/delete/update/create/move/mark-style tools are
excluded by construction, not by review. The default bindings are
logical names the host config overrides with the server's real names;
overrides go through the same validation.

Privacy shape: arguments sent to a provider are fixed, bounded labels
(limit/window only) -- never private text, names or search terms
derived from evidence. Extraction is local: payload fields are
whitelisted per family, bounded, screened, and turned into evidence
records whose deadline/person/calendar-proximity cues specificity.py
can read. Message bodies are never extracted (awaiting-reply metadata
only, and only when a transport explicitly supplies a confirmed
waiting state -- it is never inferred from direction; the
metadata-only WhatsApp adapter supplies none, so messaging follow-up
generation is descoped there); health is aggregates only.
Explicit completed/cancelled agenda rows are resolutions: they carry
no evidence text and instead withdraw the matching record, so stale
evidence is retracted rather than preserved. Absence from a bounded
view is still never a deletion. Records stay on the host as
grant-bound evidence; nothing here performs network or model I/O.
"""
import hashlib
import os
import re
from dataclasses import dataclass
from datetime import date, datetime
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from . import regions, specificity
from .collector_primitives import LocalRecord, MAX_TEXT, safe_text, ReadFailure

ADAPTER_ID = "mcp-readonly"
# The Hermes MCP server that serves the owner's own mail, calendar, reminders,
# messages, contacts and notes. Name it differently with COCO_PERSONAL_SERVER.
PERSONAL_SERVER = os.environ.get("COCO_PERSONAL_SERVER") or "personal_ro"
if not re.fullmatch(r"[a-z][a-z0-9_]{0,47}", PERSONAL_SERVER):
    raise ValueError("COCO_PERSONAL_SERVER must be a lowercase server name")
PERSONAL_PROVIDER = PERSONAL_SERVER.replace("_", "-")
CONVERSATION_ADAPTER = "native-sessions"
ROOT_KINDS = ("mail", "calendar", "reminders", "messages", "contacts",
              "notes", "home", "projects", "health")
# Families that predate this framework; grant-source accepts all of them.
ALL_ROOT_KINDS = ("memory", "document", "web", "conversations") + ROOT_KINDS
MAX_RECORDS_PER_FETCH = 50
DEFAULT_LIMIT = 20
MAX_FIELD = 280
MAX_PAYLOAD_RECORDS = 200

# Per-family shape, as data: evidence category, whitelisted payload
# fields (anything else a provider returns is dropped unread), and the
# fixed bounded arguments for the fetch. Adding a family is adding a
# row here plus an extractor; no owner data belongs in this table.
FAMILIES = {
    "mail": dict(category="email", fields=(
        "id", "subject", "sender", "from", "date", "received_at",
        "snippet", "preview", "due", "amount", "facts")),
    "calendar": dict(category="calendar", fields=(
        "id", "title", "summary", "start", "starts_at", "end", "location",
        "attendees", "organizer", "status")),
    "reminders": dict(category="calendar", fields=(
        "id", "title", "due", "due_at", "list", "completed")),
    "messages": dict(category="messaging", fields=(
        "id", "person", "contact", "last_direction", "direction",
        "last_at", "waiting_since", "unread", "state")),
    "contacts": dict(category="contacts", fields=(
        "id", "name", "birthday", "birth_date")),
    "notes": dict(category="notes", fields=(
        "id", "title", "snippet", "preview", "modified_at", "updated_at")),
    "home": dict(category="home", fields=(
        "id", "entity", "name", "state", "changed_at", "area")),
    "projects": dict(category="project", fields=(
        "id", "name", "title", "status", "due", "version", "updated_at",
        "next_run")),
    "health": dict(category="health", fields=(
        "id", "metric", "name", "value", "unit", "date", "period")),
}

# Default logical read-tool names per provider/family. Host config
# overrides these with the installed server's real tool names; every
# name, default or override, must pass validate_read_tool().
DEFAULT_BINDINGS = {
    PERSONAL_PROVIDER: {
        "mail": "mail_search", "calendar": "calendar_list_events",
        "reminders": "reminders_list", "messages": "messages_list_threads",
        "contacts": "contacts_search", "notes": "notes_search",
    },
    "outlook-mcp": {
        "mail": "mail_search", "calendar": "calendar_list_events",
    },
    "home-assistant-mcp": {
        "home": "home_get_states",
    },
    "projects-mcp": {
        "projects": "projects_list",
    },
    "health-export": {
        "health": "health_get_summary",
    },
    # The owner's iPhone is the health source: Coco reads HealthKit
    # on-device and syncs bounded aggregates (see device_health).
    # There is no server-side health account to read.
    "iphone-device": {
        "health": "health_get_summary",
    },
}
PROVIDERS = tuple(DEFAULT_BINDINGS)

_READ_VERBS = frozenset(
    "search list get read view fetch history status show find lookup "
    "summary states events threads".split())
_WRITE_VERBS = frozenset(
    "send delete remove update create add edit move mark reply forward "
    "archive trash complete set write post publish invite cancel accept "
    "decline snooze assign upload import export_all purge clear reset "
    "toggle turn call run execute trigger".split())
_TOOL_NAME = re.compile(r"[a-z][a-z0-9_]{1,63}\Z")
_PROVIDER_ID = re.compile(r"[a-z][a-z0-9-]{1,63}\Z")


def validate_read_tool(name):
    """True only for a tool name that is read-only by construction.

    The name must be snake_case, carry at least one read verb, and
    carry no write verb as a whole token. ``mail_delete``,
    ``send_message``, ``mark_read`` (mark is a write) and bare nouns
    all fail; there is no allowlist exception path.
    """
    if type(name) is not str or not _TOOL_NAME.fullmatch(name):
        return False
    tokens = name.split("_")
    return len(tokens) >= 2 and bool(set(tokens) & _READ_VERBS) \
        and not (set(tokens) & _WRITE_VERBS)


def resolve_binding(provider, kind, binding=None):
    """Validated tool name for (provider, kind), or raise ValueError.

    ``binding`` is host config: {provider: {kind: tool_name}} merged
    over DEFAULT_BINDINGS. An unknown provider/kind, or any tool name
    that is not read-only by construction, is rejected before any
    transport exists to call.
    """
    if type(provider) is not str or not _PROVIDER_ID.fullmatch(provider):
        raise ValueError("invalid provider")
    if kind not in FAMILIES:
        raise ValueError("invalid collector kind")
    merged = {p: dict(kinds) for p, kinds in DEFAULT_BINDINGS.items()}
    for prov, kinds in (binding or {}).items():
        if type(prov) is not str or not _PROVIDER_ID.fullmatch(prov) \
                or type(kinds) is not dict:
            raise ValueError("invalid binding")
        for fam, tool in kinds.items():
            if fam not in FAMILIES or not validate_read_tool(tool):
                raise ValueError("binding tool is not read-only: %s/%s"
                                 % (prov, fam))
            merged.setdefault(prov, {})[fam] = tool
    tool = merged.get(provider, {}).get(kind)
    if tool is None:
        raise ValueError("no read tool bound for %s/%s" % (provider, kind))
    if not validate_read_tool(tool):
        raise ValueError("bound tool is not read-only")
    return tool


def grant_command(kind, provider):
    """Exact admin command that creates the grant for one source.

    Reported verbatim when a configured source is ungranted; the
    collector itself never creates or widens a grant.
    """
    if kind not in ALL_ROOT_KINDS:
        raise ValueError("invalid kind")
    if type(provider) is not str or not _PROVIDER_ID.fullmatch(provider):
        raise ValueError("invalid provider")
    adapter = ADAPTER_ID if kind in ROOT_KINDS else (
        "web-discovery" if kind == "web" else
        CONVERSATION_ADAPTER if kind == "conversations" else "local-files")
    operations = ("discover,read,index,synthesize" if kind == "web"
                  else "read,index,synthesize")
    return ("coco_admin grant-source --kind %s --provider %s "
            "--adapter %s --operations %s "
            "--sensitivity %s" % (
                kind, provider, adapter, operations,
                "ordinary" if kind == "web" else "personal"))


def collect_command(kind, provider):
    if kind not in ALL_ROOT_KINDS:
        raise ValueError("invalid kind")
    if type(provider) is not str or not _PROVIDER_ID.fullmatch(provider):
        raise ValueError("invalid provider")
    return "coco_admin collect --kind %s --provider %s" % (kind, provider)


def fetch_arguments(kind, *, limit=DEFAULT_LIMIT):
    """Fixed bounded arguments: labels and limits only, never private
    terms. A provider search therefore runs its own recent/unread
    view; relevance is decided locally after extraction."""
    if kind not in FAMILIES:
        raise ValueError("invalid collector kind")
    limit = max(1, min(int(limit), MAX_RECORDS_PER_FETCH))
    return dict(limit=limit, window="recent", view="summary")


@dataclass(frozen=True)
class NormalizedPage:
    """Trusted provider adapter output, never constructed from raw MCP fields.

    ``resolved`` holds native ids (already hashed by the adapter, in
    the same form as ``rows`` ids) of explicitly completed/cancelled
    items: positive resolution signals that withdraw matching
    evidence. It is never populated from mere absence.
    """
    rows: tuple
    fetched: int
    rejected: int
    partial: bool
    resolved: tuple = ()


@dataclass
class CollectionResult:
    kind: str
    provider: str
    status: str            # ready | empty | ungranted | unavailable | partial
    records: tuple = ()
    cues: tuple = ()       # specificity signals extracted locally
    grant_command: str = ""
    fetched: int = 0
    rejected: int = 0
    reason: str = ""
    resolved_keys: tuple = ()   # record keys explicitly resolved


def _clean(value, limit=MAX_FIELD):
    if type(value) is not str:
        return ""
    text = " ".join(value.split())
    return text[:limit].rstrip()


def _date_text(value):
    """ISO date (YYYY-MM-DD) from a payload date/datetime, or ''."""
    text = _clean(value, 64)
    match = re.search(r"\d{4}-\d{2}-\d{2}", text)
    if match and specificity.parse_date(match[0]):
        return match[0]
    parsed = specificity.parse_date(text)
    return parsed.isoformat() if parsed else ""


_DATETIME_RE = re.compile(r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}")
_DATE_RE = re.compile(r"(\d{4}-\d{2}-\d{2})\Z")


def _event_time(value):
    """Full ISO timestamp preserved; a bare date is local midnight.

    Part 4 Task 4.1: a supplied full timestamp (with time component) is kept
    exactly as the provider/adapter supplied it, and a date-only value is
    interpreted in this host's time zone rather than assumed to be midnight UTC.
    """
    text = _clean(value, 64)
    if not text:
        return None
    if _DATETIME_RE.search(text):
        # Preserve the full timestamp; only validate it parses as a datetime.
        try:
            datetime.fromisoformat(text.replace("Z", "+00:00"))
        except ValueError:
            return None
        return text
    match = _DATE_RE.match(text)
    if match and specificity.parse_date(match[1]):
        try:
            day = date.fromisoformat(match[1])
            local = datetime(day.year, day.month, day.day,
                             tzinfo=ZoneInfo(regions.timezone_name()))
            return local.isoformat(timespec="seconds")
        except (ValueError, ZoneInfoNotFoundError):
            return None
    return None


def _temporal_fields(kind, raw):
    """(source_time, occurred_at, due_at, effective_at, expires_at) for a row.

    ``source_time`` is the activity time (source update) that drives recency;
    ``occurred_at`` is when the event happened; ``due_at`` is when it is due.
    A calendar event or reminder is not "active" at its event/due date, so it
    never sets ``source_time`` from that date -- a meeting ten months away
    cannot crowd out a fresh email merely because its date is later.
    """
    occurred = _event_time(raw.get("occurred_at"))
    due = _event_time(raw.get("due_at"))
    activity = _event_time(raw.get("source_time"))
    effective = _event_time(raw.get("effective_at"))
    expires = _event_time(raw.get("expires_at"))
    if kind == "calendar":
        occurred = occurred or _event_time(raw.get("start") or raw.get("starts_at"))
        due = due or occurred
        if activity is None:
            activity = _event_time(raw.get("modified") or raw.get("updated"))
    elif kind == "reminders":
        due = due or _event_time(raw.get("due"))
        if activity is None:
            activity = _event_time(raw.get("modified") or raw.get("updated"))
    elif kind == "mail":
        occurred = occurred or _event_time(raw.get("date") or raw.get("received_at"))
        activity = activity or occurred
    elif kind == "messages":
        occurred = occurred or _event_time(raw.get("waiting_since") or raw.get("last_at"))
        activity = activity or occurred
    elif kind == "notes":
        if activity is None:
            activity = _event_time(raw.get("modified_at") or raw.get("updated_at"))
    elif kind == "home":
        if activity is None:
            activity = _event_time(raw.get("changed_at"))
    elif kind == "projects":
        if activity is None:
            activity = _event_time(raw.get("updated_at"))
        due = due or _event_time(raw.get("due") or raw.get("next_run"))
    elif kind == "health":
        occurred = occurred or _event_time(raw.get("date"))
    return activity, occurred, due, effective, expires


def _stable_id(kind, provider, row, fallback):
    native = _clean(str(row.get("id") or ""), 200) or fallback
    digest = hashlib.sha256(
        ("%s\x00%s\x00%s" % (provider, kind, native)).encode()).hexdigest()
    return digest[:40]


def _rows(payload):
    if isinstance(payload, dict):
        for key in ("items", "results", "messages", "events", "records",
                    "threads", "contacts", "reminders", "notes",
                    "entities", "projects", "metrics"):
            if isinstance(payload.get(key), list):
                return payload[key][:MAX_PAYLOAD_RECORDS]
        return [payload]
    if isinstance(payload, list):
        return payload[:MAX_PAYLOAD_RECORDS]
    return []


def _whitelist(kind, row):
    if not isinstance(row, dict):
        return None
    fields = FAMILIES[kind]["fields"]
    return {k: row[k] for k in fields if k in row}


# --- local extraction: one evidence record per payload row ----------
# Text shape is deliberate: a heading naming the thing, then cue lines
# specificity.extract_signals reads generically (deadline/person/
# project). Only whitelisted, bounded fields are used.

def _extract_mail(row):
    facts = row.get("facts")
    if facts:
        return facts, _date_text(row.get("date") or row.get("received_at"))
    subject = _clean(row.get("subject")) or "Mail"
    sender = _clean(row.get("sender") or row.get("from"), 80)
    snippet = _clean(row.get("snippet") or row.get("preview"))
    due = _date_text(row.get("due")) or _date_text(snippet) \
        or _date_text(subject)
    lines = ["# " + subject]
    if sender:
        lines.append("From: " + sender)
    if snippet:
        lines.append(snippet if snippet.endswith((".", "!", "?"))
                     else snippet + ".")
    if due and specificity._DEADLINE_CUE.search(subject + " " + snippet):
        lines.append("Deadline: %s %s" % (subject, due))
    return "\n".join(lines), _date_text(row.get("date")
                                        or row.get("received_at"))


def _extract_calendar(row):
    title = _clean(row.get("title") or row.get("summary")) or "Event"
    start = _date_text(row.get("start") or row.get("starts_at"))
    location = _clean(row.get("location"), 80)
    lines = ["# " + title]
    if start:
        lines.append("Appointment: %s on %s." % (title, start))
        lines.append("Deadline: %s %s" % (title, start))
    if location:
        lines.append("Location: " + location)
    return "\n".join(lines), start


def _extract_reminders(row):
    if row.get("completed") is True:
        return None, None
    title = _clean(row.get("title")) or "Reminder"
    due = _date_text(row.get("due") or row.get("due_at"))
    lines = ["# " + title]
    if due:
        lines.append("Deadline: %s %s" % (title, due))
    listing = _clean(row.get("list"), 80)
    if listing:
        lines.append("List: " + listing)
    return "\n".join(lines), due


def _extract_messages(row):
    # Metadata only: who, which explicit state, since when. A body field
    # in the payload is not whitelisted and never reaches evidence. A
    # direction alone never means someone is waiting for a reply: an
    # outbound message can be a closing thank-you, and an inbound message
    # can be a notification. Only a confirmed waiting state may suggest a
    # follow-up.
    person = _clean(row.get("person") or row.get("contact"), 80)
    if not person:
        return None, None
    state = _clean(row.get("state"), 20).casefold()
    direction = _clean(row.get("last_direction")
                       or row.get("direction"), 20).casefold()
    since = _date_text(row.get("waiting_since") or row.get("last_at"))
    lines = ["# " + person]
    if state in ("awaiting_reply", "awaiting", "waiting", "open"):
        lines.append("Awaiting reply from: " + person)
        if since:
            lines.append("Waiting since " + since + ".")
    elif state in ("response_received", "replied", "resolved"):
        lines.append("%s has replied; no follow-up needed." % person)
    elif direction in ("outbound", "sent", "outgoing", "me"):
        lines.append("Recent outbound message to %s%s." % (
            person, ((" on " + since) if since else "")))
    elif direction in ("inbound", "received", "incoming"):
        lines.append("Recent inbound message from %s%s." % (
            person, ((" on " + since) if since else "")))
    else:
        lines.append("Recent thread with %s%s." % (
            person, ((" on " + since) if since else "")))
    return "\n".join(lines), since


def _extract_contacts(row):
    name = _clean(row.get("name"), 80)
    birthday = _date_text(row.get("birthday") or row.get("birth_date"))
    if not name or not birthday:
        return None, None
    # Year is the birth year; proximity uses the next occurrence, which
    # the host-side cue computation resolves from month/day. The record
    # keeps month/day only, never the birth year.
    month_day = birthday[5:]
    lines = ["# %s birthday" % name,
             "Birthday: %s %s" % (name, month_day),
             "%s has a birthday on %s." % (name, month_day)]
    return "\n".join(lines), None


def _extract_notes(row):
    title = _clean(row.get("title")) or "Note"
    snippet = _clean(row.get("snippet") or row.get("preview"))
    lines = ["# " + title]
    if snippet:
        lines.append(snippet if snippet.endswith((".", "!", "?"))
                     else snippet + ".")
    return "\n".join(lines), _date_text(row.get("modified_at")
                                        or row.get("updated_at"))


def _extract_home(row):
    name = _clean(row.get("name") or row.get("entity"), 80)
    state = _clean(row.get("state"), 80)
    if not name or not state:
        return None, None
    area = _clean(row.get("area"), 80)
    lines = ["# " + name, "%s is %s%s." % (
        name, state, (" in " + area) if area else "")]
    return "\n".join(lines), _date_text(row.get("changed_at"))


def _extract_projects(row):
    name = _clean(row.get("name") or row.get("title"), 80)
    if not name:
        return None, None
    status = _clean(row.get("status"), 80)
    version = _clean(row.get("version"), 20)
    due = _date_text(row.get("due") or row.get("next_run"))
    lines = ["# " + name, "Project: " + name]
    if status:
        lines.append("%s status is %s." % (name, status))
    if version:
        lines.append("%s released version %s." % (name, version))
    if due:
        lines.append("Deadline: %s %s" % (name, due))
    return "\n".join(lines), _date_text(row.get("updated_at")) or due


def _extract_health(row):
    # Aggregates only: metric name, bounded value, period. Raw samples
    # are not whitelisted and never reach evidence.
    metric = _clean(row.get("metric") or row.get("name"), 80)
    value = row.get("value")
    if not metric or type(value) not in (int, float):
        return None, None
    unit = _clean(row.get("unit"), 20)
    period = _clean(row.get("period"), 40)
    lines = ["# " + metric,
             "%s is %s%s%s." % (metric, value, (" " + unit) if unit else "",
                                (" for " + period) if period else "")]
    return "\n".join(lines), _date_text(row.get("date"))


_EXTRACTORS = {
    "mail": _extract_mail, "calendar": _extract_calendar,
    "reminders": _extract_reminders, "messages": _extract_messages,
    "contacts": _extract_contacts, "notes": _extract_notes,
    "home": _extract_home, "projects": _extract_projects,
    "health": _extract_health,
}


def _is_resolved(kind, row):
    """Explicit completion/cancellation only; absence never resolves."""
    if kind == "reminders":
        return row.get("completed") is True
    if kind == "calendar":
        return _clean(row.get("status"), 20).casefold() in (
            "cancelled", "canceled")
    return False


def resolved_keys(kind, provider, payload):
    """Record keys an explicit completed/cancelled signal withdraws.

    Adapter pages carry pre-hashed native ids in ``resolved``; generic
    payloads carry completed/cancelled rows. A resolved row without a
    stable id cannot withdraw anything and is ignored.
    """
    keys, seen = [], set()

    def add(native_id):
        if type(native_id) is not str or not native_id:
            return
        key = (kind, _stable_id(kind, provider, {"id": native_id}, ""))
        if key not in seen:
            seen.add(key)
            keys.append(key)

    if type(payload) is NormalizedPage:
        for native_id in payload.resolved:
            add(native_id)
        rows = payload.rows
    else:
        rows = _rows(payload)
    for raw in rows:
        row = _whitelist(kind, raw)
        if row is not None and _is_resolved(kind, row):
            add(_clean(str(row.get("id") or ""), 200))
    return tuple(keys)


def extract_records(kind, provider, payload, *, limit=DEFAULT_LIMIT):
    """Payload -> (records, fetched, rejected). Pure and local."""
    limit = max(1, min(int(limit), MAX_RECORDS_PER_FETCH))
    normalized = payload if type(payload) is NormalizedPage else None
    rows = normalized.rows if normalized is not None else _rows(payload)
    records, rejected = [], normalized.rejected if normalized is not None else 0
    for index, raw in enumerate(rows):
        row = _whitelist(kind, raw)
        if row is not None and _is_resolved(kind, row):
            continue
        if len(records) >= limit:
            continue
        if row is None:
            rejected += 1
            continue
        text, _source_date = _EXTRACTORS[kind](row)
        if not text:
            rejected += 1
            continue
        text = text[:MAX_TEXT].rstrip()
        try:
            safe_text(text)
        except ReadFailure:
            rejected += 1
            continue
        # Distinct temporal fields: activity time drives recency;
        # the event/due date is carried separately, never conflated.
        activity, occurred, due, effective, expires = _temporal_fields(kind, raw)
        records.append(LocalRecord(
            key=(kind, _stable_id(kind, provider, row,
                                  "%s-%d" % (text[:80], index))),
            category=FAMILIES[kind]["category"], text=text,
            sensitivity="personal", source_time=activity,
            occurred_at=occurred, due_at=due,
            effective_at=effective, expires_at=expires))
    return tuple(records), normalized.fetched if normalized is not None else len(rows), rejected


def collect(kind, provider, transport, authorize, *, binding=None,
            limit=DEFAULT_LIMIT, now_ms=None):
    """One grant-gated fetch + local extraction.

    ``authorize(kind, provider) -> bool`` is consulted immediately
    before the transport call; when it is not True the transport is
    never called and the result carries the exact grant command the
    admin must run. Transport failure is ``unavailable`` with no
    records, so callers preserve last evidence instead of treating a
    failed fetch as an empty source.
    """
    tool = resolve_binding(provider, kind, binding)
    if not callable(transport) or not callable(authorize):
        raise ValueError("transport and authorize must be callable")
    if authorize(kind, provider) is not True:
        return CollectionResult(
            kind, provider, "ungranted",
            grant_command=grant_command(kind, provider),
            reason="no_live_grant")
    try:
        payload = transport(provider, tool,
                            fetch_arguments(kind, limit=limit))
    except Exception:
        return CollectionResult(kind, provider, "unavailable",
                                reason="transport_failed")
    records, fetched, rejected = extract_records(
        kind, provider, payload, limit=limit)
    resolved = resolved_keys(kind, provider, payload)
    cues = tuple(specificity.extract_signals(
        [dict(text=r.text, category=r.category, record_id="",
              revision="", web=False, source_time=r.source_time)
         for r in records], now_ms=now_ms))
    status = "ready" if records or resolved else "empty"
    if (type(payload) is NormalizedPage and (payload.partial or rejected)) or (records and rejected):
        status = "partial"
    return CollectionResult(kind, provider, status, records=records,
                            cues=cues, fetched=fetched,
                            rejected=rejected, resolved_keys=resolved)
