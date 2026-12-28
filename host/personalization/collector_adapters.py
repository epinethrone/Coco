"""Translate explicitly selected read tools into bounded collector summaries.

The host uses the native Hermes MCP dispatcher. This module owns no
sessions, credentials or grants. It never follows a provider-supplied URL.
"""
from datetime import date, datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
import hashlib
import json
import re

from personalization import mail_understanding, mcp_collectors as mc

_WINDOW_HOURS = 168
# Calendar window: the agenda read stays a bounded 168h (7-day) forward
# window, with no lookback. This observes changes, cancellations and
# completions; it is not an unbounded calendar mirror. An event enters evidence
# when it enters this window, a cancellation inside the window now
# resolves that evidence explicitly, and reminder completion is read
# explicitly regardless of due date. Widening the window would spend
# the bounded record limit on far-future events and crowd out the
# near-term agenda the feed can act on; temporal-field separation
# (4.1) already keeps far events from posing as fresh activity.
# Known limit: an event moved out of the window without a cancellation
# signal is absent, and absence never withdraws evidence.
_MAX_PAGES = 3
_MAIL_TOOLS = {mc.PERSONAL_PROVIDER: (mc.PERSONAL_SERVER, "icloud__mail_search_messages"),
               "outlook-mcp": ("outlook", "outlook_list_messages")}
_MAIL_BODY_TOOLS = {mc.PERSONAL_PROVIDER: (mc.PERSONAL_SERVER, "icloud__mail_get_message"),
                    "outlook-mcp": ("outlook", "outlook_read_message")}
_AGENDA_TOOLS = {
    "calendar": ("calendar_list_events", "icloud__calendar_list_events"),
    "reminders": ("reminders_list", "icloud__reminders_list_reminders"),
}
_NOTES_TOOL = "icloud__notes_list_notes"
_MESSAGES_TOOL = "whatsapp__list_chats"
_CONTACTS_TOOL = "icloud__contacts_list_birthdays"
# Read only by interest_history, which keeps subjects and never this text.
_NOTE_TEXT_TOOL = "icloud__notes_read_note"
_NOTE_FOLDERS_TOOL = "icloud__notes_list_folders"
_MESSAGE_TEXT_TOOL = "whatsapp__list_messages"
# Home Assistant: the installed server exposes mostly write/intent tools
# with no tool filter. The only read surface used here is the live-context
# tool, registered restricted to exactly this one tool (see
# connector_cli.native_reader) and always called with the fixed domain
# allowlist below -- never person/device_tracker/camera/lock/alarm/media,
# so location and security state cannot enter evidence.
_HOME_SERVER = "homeassistant"
_HOME_TOOL = "homeassistant__GetLiveContext"
_HOME_DOMAINS = ("weather", "climate", "binary_sensor", "sensor")
_HOME_DEVICE_CLASSES = frozenset((
    "temperature", "humidity", "battery", "power", "energy", "illuminance",
    "pressure", "carbon_dioxide", "pm25", "moisture", "occupancy", "motion",
    "door", "window", "opening", "smoke", "gas", "problem", "connectivity",
    "aqi", "precipitation", "wind_speed", "voltage", "current"))
_HOME_MAX_TEXT = 64 * 1024
_HOME_FRESH_HOURS = 6
_NATIVE_TOOLS = (frozenset(_MAIL_TOOLS.values())
                 | frozenset((mc.PERSONAL_SERVER, native_tool)
                             for _, native_tool in _AGENDA_TOOLS.values())
                 | {(mc.PERSONAL_SERVER, tool) for tool in
                    (_NOTES_TOOL, _MESSAGES_TOOL, _CONTACTS_TOOL,
                     _NOTE_TEXT_TOOL, _NOTE_FOLDERS_TOOL, _MESSAGE_TEXT_TOOL)}
                 | {(_HOME_SERVER, _HOME_TOOL)}
                 | frozenset(_MAIL_BODY_TOOLS.values()))
_MAX_NATIVE_RESULT_CHARS = 512 * 1024


def _native_payload(raw, *, plain_text=False):
    if type(raw) is not str or len(raw) > _MAX_NATIVE_RESULT_CHARS:
        raise ValueError("invalid Hermes read result")
    envelope = json.loads(raw)
    if (type(envelope) is not dict or "error" in envelope
            or envelope.get("truncated") is True or "result" not in envelope):
        raise ValueError("unavailable Hermes read result")
    payload = envelope.get("structuredContent", envelope["result"])
    if type(payload) is str and not plain_text:
        payload = json.loads(payload)
    # MCP SDKs wrap non-object structured output in a single result field.
    if type(payload) is dict and payload.keys() == {"result"}:
        payload = payload["result"]
    if type(payload) is str:
        # Text-result tools (Home Assistant live context): keep the
        # bounded text under its result key; adapters that expect
        # structured rows reject it in their own validation.
        if len(payload) > _MAX_NATIVE_RESULT_CHARS:
            raise ValueError("invalid Hermes read payload")
        return {"result": payload}
    if type(payload) not in (dict, list) or (type(payload) is dict and "error" in payload):
        raise ValueError("invalid Hermes read payload")
    return payload


def call_hermes_read(server, tool, arguments, *, authorized, discover=None):
    """Use only the selected native read tool; preserve Hermes tool admission."""
    if (server, tool) not in _NATIVE_TOOLS or authorized() is not True:
        raise PermissionError("read tool or grant unavailable")
    from tools.mcp.manager import discover_mcp_tools
    from tools.mcp.schema import mcp_prefixed_tool_name
    from tools.registry import registry

    name = mcp_prefixed_tool_name(server, tool)
    discover = discover_mcp_tools if discover is None else discover
    if name not in discover(allowed_mcp_names=[server]):
        raise RuntimeError("Hermes read tool not available")
    entry = registry.get_entry(name)
    if entry is None or entry.toolset != f"mcp-{server}":
        raise RuntimeError("unexpected Hermes read tool owner")
    if authorized() is not True:
        raise PermissionError("read grant unavailable")
    return _native_payload(registry.dispatch(name, arguments),
                           plain_text=tool == _MESSAGE_TEXT_TOOL)


def _timestamp(value, *, imap):
    if type(value) is not str or len(value) > 80:
        return None
    try:
        if imap:
            try:
                value = parsedate_to_datetime(value)
            except ValueError:
                value = datetime.fromisoformat(value.replace("Z", "+00:00"))
        else:
            value = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if value.utcoffset() is None:
            return None
        return value.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    except (ValueError, OverflowError):
        return None


def _normalized(row, namespace=None):
    if type(row) is not dict:
        return None
    subject = mc._clean(row.get("subject"))
    if namespace is not None:
        uid = row.get("uid")
        if type(uid) is not int or not 1 <= uid <= 0xFFFFFFFF:
            return None
        native_id = f"{namespace}:{uid}"
        timestamp = _timestamp(row.get("date"), imap=True)
        sender, preview = "", ""
        folder, _, validity_text = namespace.partition(":")
        native_ref = {"folder": folder, "uid": uid, "uidvalidity": int(validity_text)}
    else:
        native_id = row.get("id")
        timestamp = _timestamp(row.get("receivedDateTime"), imap=False)
        source = row.get("from")
        address = source.get("emailAddress") if type(source) is dict else None
        sender = mc._clean(address.get("name"), 80) if type(address) is dict else ""
        preview = mc._clean(row.get("bodyPreview"))
        native_ref = {"id": native_id}
    if (type(native_id) is not str or not native_id.isascii()
            or not native_id.isprintable() or not 1 <= len(native_id) <= 1024
            or not subject or timestamp is None):
        return None
    return (dict(id=hashlib.sha256(native_id.encode()).hexdigest(),
                 subject=subject, sender=sender, preview=preview, date=timestamp),
            native_ref)


def _fetch_mail_body(provider, native_ref, call, authorize):
    """Read one candidate body through the selected read tool, or None."""
    target = _MAIL_BODY_TOOLS.get(provider)
    if target is None or authorize("mail", provider) is not True:
        return None
    server, native_tool = target
    try:
        if provider == "outlook-mcp":
            page = call(server, native_tool, {"id": native_ref["id"]})
            if type(page) is not dict:
                return None
            body = page.get("body")
        else:
            page = call(server, native_tool, dict(
                folder=native_ref["folder"], uid=native_ref["uid"],
                uidvalidity=native_ref["uidvalidity"]))
            if type(page) is not dict or page.get("safety_warnings"):
                return None
            body = page.get("text")
    except Exception:
        return None
    if type(body) is not str or not body.strip():
        return None
    return body[:30000]


def collect_mail(provider, tool, arguments, *, call, authorize, now):
    """Use only the named mail binding; recheck the grant before each call.

    ``call(server, native_tool, args)`` is the installed Hermes client's
    structured-result seam, also injected in disposable tests. No default
    transport is registered here. A full Outlook response is partial since
    the exposed list tool has no cursor argument.
    """
    target = _MAIL_TOOLS.get(provider)
    if target is None or tool not in ("mail_search", target[1]):
        raise ValueError("unsupported mail binding")
    server, native_tool = target
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid mail limit")

    def fetch(args):
        if authorize("mail", provider) is not True:
            raise PermissionError("mail grant unavailable")
        return call(server, native_tool, args)

    rows, native_refs, seen = [], [], set()
    fetched = rejected = 0

    def accept(batch, namespace=None):
        nonlocal fetched, rejected
        fetched += len(batch)
        for entry in batch:
            normalized = _normalized(entry, namespace)
            if normalized is None:
                rejected += 1
                continue
            record, native_ref = normalized
            if record["id"] in seen:
                rejected += 1
                continue
            seen.add(record["id"])
            rows.append(record)
            native_refs.append(native_ref)

    if provider == "outlook-mcp":
        since = (now.astimezone(timezone.utc) - timedelta(hours=_WINDOW_HOURS))
        response = fetch(dict(folder="inbox", top=limit,
                              since=since.isoformat(timespec="seconds").replace("+00:00", "Z")))
        batch = response.get("value") if type(response) is dict else response
        if type(batch) is not list or len(batch) > limit:
            raise ValueError("invalid Outlook mail page")
        accept(batch)
        partial = (len(batch) == limit or bool(type(response) is dict
                                               and response.get("@odata.nextLink")))
    else:
        offset = 0
        identity = None
        partial = True
        for _ in range(_MAX_PAGES):
            remaining = limit - offset
            page = fetch(dict(folder="INBOX", since_hours=_WINDOW_HOURS,
                              limit=remaining, offset=offset))
            if type(page) is not dict:
                raise ValueError("invalid iCloud mail envelope")
            batch, validity = page.get("messages"), page.get("uidvalidity")
            total, returned, echoed_offset = (page.get(k) for k in
                                               ("total_matches", "returned", "offset"))
            complete = page.get("complete")
            if (page.get("folder") != "INBOX" or type(validity) is not int
                    or not 1 <= validity <= 0xFFFFFFFF or type(batch) is not list
                    or type(returned) is not int or returned != len(batch) or returned > remaining
                    or type(echoed_offset) is not int or echoed_offset != offset
                    or type(total) is not int or total < offset + returned
                    or type(complete) is not bool):
                raise ValueError("invalid iCloud mail page")
            if identity is not None and identity != (validity, total):
                raise ValueError("iCloud search changed while paging")
            identity = (validity, total)
            accept(batch, f"INBOX:{validity}")
            offset += returned
            partial = not complete or offset < total
            if not complete or offset == total or not returned or offset == limit:
                break
    # Stage B: classify candidates and selectively read their bodies.
    for index, row in enumerate(rows):
        mail_type = mail_understanding.classify_mail(
            row["subject"], row["sender"], row["preview"])
        if mail_type is None:
            continue
        body = _fetch_mail_body(provider, native_refs[index], call, authorize)
        if body is None:
            continue
        facts = mail_understanding.extract_facts(
            mail_type, body, subject=row["subject"], sender=row["sender"])
        rendered = mail_understanding.render_facts(mail_type, facts, row["subject"])
        if rendered:
            row["facts"] = rendered
    return mc.NormalizedPage(tuple(rows), fetched, rejected, partial)


def _native_id(*parts):
    if any(type(part) is not str or not 1 <= len(part) <= 1024
           or not part.isprintable() for part in parts):
        return None
    encoded = json.dumps(parts, ensure_ascii=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode()).hexdigest()


def _calendar_stamp(value):
    """Full provider timestamp preserved; a bare date is owner-local midnight.

    Delegates to the shared temporal helper so a date-only value is never
    assumed to be midnight UTC.
    """
    return mc._event_time(value)


def _calendar_key(row):
    if type(row) is not dict:
        return None
    start = row.get("start")
    calendar, uid = row.get("calendar"), row.get("uid")
    occurrence = row.get("recurrence_id")
    if occurrence is not None or row.get("recurring") is True:
        occurrence = _calendar_stamp(start if occurrence is None else occurrence)
        return _native_id(calendar, uid, occurrence)
    return _native_id(calendar, uid)


def _calendar_cancelled(row):
    return (type(row) is dict and str(row.get("status", "")).casefold()
            in ("cancelled", "canceled"))


def _calendar_event(row):
    if type(row) is not dict or _calendar_cancelled(row):
        return None
    start = row.get("start")
    stamp = _calendar_stamp(start)
    title = mc._clean(row.get("summary"))
    key = _calendar_key(row)
    if not (key and title and stamp):
        return None
    # The meeting's date is when it occurs/due, not its activity time: a
    # meeting ten months away must not crowd out a fresh email.
    return dict(id=key, title=title, start=start,
                location=mc._clean(row.get("location"), 80),
                occurred_at=stamp, due_at=stamp)


def _reminder_key(row):
    return _native_id(row.get("id")) if type(row) is dict else None


def _active_reminder(row):
    if type(row) is not dict or row.get("completed", False) is not False:
        return None
    key, title = _reminder_key(row), mc._clean(row.get("title"))
    due = row.get("due")
    stamp = mc._event_time(due)
    if not key or not title or (due is not None and stamp is None):
        return None
    # Due date is when it is due, never its activity time.
    return dict(id=key, title=title, due=due, due_at=stamp)


def collect_agenda(kind, provider, tool, arguments, *, call, authorize, now):
    """One capped iCloud agenda read; a limited view never implies deletion.

    Explicit completed reminders / cancelled events are resolutions:
    they withdraw matching evidence instead of being
    dropped while stale evidence is preserved. Reminders therefore
    take a second, grant-rechecked completed read; if that read is
    unavailable the active view still stands and the page is partial,
    with no resolution claimed.
    """
    target = _AGENDA_TOOLS.get(kind)
    if provider != mc.PERSONAL_PROVIDER or target is None or tool not in target:
        raise ValueError("unsupported agenda binding")
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid agenda limit")
    _, native_tool = target

    def fetch(args):
        if authorize(kind, provider) is not True:
            raise PermissionError("agenda grant unavailable")
        page = call(mc.PERSONAL_SERVER, native_tool, args)
        if type(page) is not dict:
            raise ValueError("invalid agenda envelope")
        return page

    def batch_of(page, rows_key, count_key):
        batch, count, complete = (page.get(rows_key), page.get(count_key),
                                  page.get("complete"))
        if (type(batch) is not list or len(batch) > limit
                or type(count) is not int or count < len(batch)
                or type(complete) is not bool):
            raise ValueError("invalid agenda page")
        return batch, count, complete

    rows, resolved, seen = [], [], set()
    fetched = rejected = 0
    partial = False

    def resolve(key):
        if key and key not in resolved:
            resolved.append(key)

    if kind == "calendar":
        start = now.astimezone(timezone.utc)
        end = start + timedelta(hours=_WINDOW_HOURS)
        page = fetch(dict(start=start.isoformat(timespec="seconds"),
                          end=end.isoformat(timespec="seconds"),
                          fields="summary", limit=limit))
        batch, count, complete = batch_of(page, "events", "total")
        fetched = len(batch)
        for raw in batch:
            if _calendar_cancelled(raw):
                key = _calendar_key(raw)
                if key:
                    resolve(key)
                else:
                    rejected += 1
                continue
            row = _calendar_event(raw)
            if row is not None and row["id"] not in seen:
                seen.add(row["id"])
                rows.append(row)
            else:
                rejected += 1
        partial = (not complete or count > len(batch)
                   or bool(page.get("series_not_expanded")))
    else:
        page = fetch(dict(completed="no", limit=limit))
        batch, count, complete = batch_of(page, "reminders", "count")
        fetched = len(batch)
        for raw in batch:
            if type(raw) is dict and raw.get("completed") is True:
                key = _reminder_key(raw)
                if key:
                    resolve(key)
                else:
                    rejected += 1
                continue
            row = _active_reminder(raw)
            if row is not None and row["id"] not in seen:
                seen.add(row["id"])
                rows.append(row)
            else:
                rejected += 1
        partial = not complete or count > len(batch) or len(batch) == limit
        # Explicit completions: the only way a completed reminder can
        # retract its evidence. Failure here never loses the active
        # view and never claims a resolution it did not observe.
        try:
            done_page = fetch(dict(completed="only", limit=limit))
            done, done_count, done_complete = batch_of(
                done_page, "reminders", "count")
        except Exception:
            partial = True
        else:
            fetched += len(done)
            for raw in done:
                if type(raw) is dict and raw.get("completed") is True:
                    key = _reminder_key(raw)
                    if key:
                        resolve(key)
                    else:
                        rejected += 1
                else:
                    rejected += 1
            partial = (partial or not done_complete
                       or done_count > len(done) or len(done) == limit)
    if resolved:
        # A resolution observed in the same collection wins over an
        # active row for the same item (completed between the reads).
        rows = [row for row in rows if row["id"] not in resolved]
    return mc.NormalizedPage(tuple(rows), fetched, rejected, partial,
                             resolved=tuple(resolved))


def collect_notes(provider, tool, arguments, *, call, authorize):
    """List bounded Apple Notes metadata; never search bodies or read a note."""
    if provider != mc.PERSONAL_PROVIDER or tool not in ("notes_search", _NOTES_TOOL):
        raise ValueError("unsupported notes binding")
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid notes limit")
    if authorize("notes", provider) is not True:
        raise PermissionError("notes grant unavailable")
    page = call(mc.PERSONAL_SERVER, _NOTES_TOOL, dict(limit=limit, search_body=False))
    if type(page) is not dict:
        raise ValueError("invalid notes envelope")
    batch, count = page.get("notes"), page.get("count")
    complete = page.get("complete", True)
    if (type(batch) is not list or len(batch) > limit or type(count) is not int
            or count < len(batch) or type(complete) is not bool):
        raise ValueError("invalid notes page")
    rows, seen = [], set()
    for raw in batch:
        if type(raw) is not dict or raw.get("locked") is True or raw.get("safety_warnings"):
            continue
        key = _native_id(raw.get("id"))
        title = mc._clean(raw.get("title"))
        modified = _timestamp(raw.get("modified"), imap=False)
        if not (key and title and modified) or key in seen:
            continue
        seen.add(key)
        rows.append(dict(id=key, title=title, modified_at=modified,
                         source_time=modified))
    partial = not complete or count > len(batch) or len(batch) == limit
    return mc.NormalizedPage(tuple(rows), len(batch), len(batch) - len(rows), partial)


def collect_messages(provider, tool, arguments, *, call, authorize, now):
    """Use only the WhatsApp direct-chat list with latest-message data disabled.

    Messaging follow-up generation is explicitly descoped for this
    transport: it supplies no confirmed waiting state,
    and the only direction signal (``last_is_from_me``) is bundled
    with the latest message body, which the metadata-only grant does
    not read -- and direction alone never confirms someone is waiting
    for a reply anyway. Rows therefore carry ``state="unknown"`` and
    produce neutral recent-thread evidence only; no waiting post is
    inferred, artificially or otherwise. A future transport that
    supplies an explicit waiting state without bodies can re-enable
    follow-ups through ``_extract_messages`` unchanged.
    """
    if provider != mc.PERSONAL_PROVIDER or tool not in ("messages_list_threads", _MESSAGES_TOOL):
        raise ValueError("unsupported messaging binding")
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid messaging limit")
    if authorize("messages", provider) is not True:
        raise PermissionError("messaging grant unavailable")
    batch = call(mc.PERSONAL_SERVER, _MESSAGES_TOOL, dict(
        limit=limit, page=0, sort_by="last_active", include_groups=False,
        include_last_message=False))
    if type(batch) is not list or len(batch) > limit:
        raise ValueError("invalid WhatsApp chat page")
    now = now.astimezone(timezone.utc)
    since = now - timedelta(hours=_WINDOW_HOURS)
    rows, seen = [], set()
    rejected = 0
    for raw in batch:
        if type(raw) is not dict:
            rejected += 1
            continue
        # All three fields must be null (or omitted) in the metadata-only view.
        if any(raw.get(field) is not None
               for field in ("last_message", "last_sender", "last_is_from_me")):
            raise ValueError("WhatsApp did not honor metadata-only view")
        jid = raw.get("jid")
        key = _native_id(jid) if (type(jid) is str and
                                  jid.endswith(("@s.whatsapp.net", "@lid"))) else None
        title = mc._clean(raw.get("name"), 80)
        stamp = _timestamp(raw.get("last_message_time"), imap=False)
        if (not key or not stamp or "@" in title
                or not any(c.isalpha() for c in title) or key in seen):
            rejected += 1
            continue
        when = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        if when > now:
            rejected += 1
            continue
        if when < since:
            continue
        seen.add(key)
        rows.append(dict(id=key, person=title, last_at=stamp,
                         source_time=stamp, state="unknown"))
    # The proxy returns [] on a DB error too; never mark that as a complete read.
    partial = not batch or len(batch) == limit
    return mc.NormalizedPage(tuple(rows), len(batch), rejected, partial)


def _calendar_day(value):
    if type(value) is str and len(value) == 10:
        try:
            day = date.fromisoformat(value)
            if day.isoformat() == value:
                return day
        except ValueError:
            pass
    return None


def collect_contacts(provider, tool, arguments, *, call, authorize):
    """Use the upcoming birthday view; never fetch full address book cards."""
    if provider != mc.PERSONAL_PROVIDER or tool not in ("contacts_search", _CONTACTS_TOOL):
        raise ValueError("unsupported contacts binding")
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid contacts limit")
    days = _WINDOW_HOURS // 24
    if authorize("contacts", provider) is not True:
        raise PermissionError("contacts grant unavailable")
    page = call(mc.PERSONAL_SERVER, _CONTACTS_TOOL, dict(days=days))
    if type(page) is not dict:
        raise ValueError("invalid birthday envelope")
    start = _calendar_day(page.get("from"))
    batch, count, window = page.get("birthdays"), page.get("count"), page.get("days")
    if (start is None or type(batch) is not list or type(count) is not int
            or count != len(batch) or type(window) is not int or window != days):
        raise ValueError("invalid birthday page")
    rows, seen = [], set()
    rejected = 0
    for raw in batch[:limit]:
        if type(raw) is not dict:
            rejected += 1
            continue
        key, name = _native_id(raw.get("uid")), mc._clean(raw.get("name"), 80)
        when = _calendar_day(raw.get("date"))
        ahead = raw.get("days_until")
        if (not key or key in seen or not name or "@" in name
                or not any(c.isalpha() for c in name) or when is None
                or type(ahead) is not int or not 0 <= ahead <= days
                or (when - start).days != ahead):
            rejected += 1
            continue
        seen.add(key)
        # Feed extraction retains month/day, not the occurrence year or age.
        rows.append(dict(id=key, name=name, birthday=when.isoformat()))
    return mc.NormalizedPage(tuple(rows), count, rejected, count > limit)


_HOME_FIELD = re.compile(r"^  ([a-z_]+):\s*(.*?)\s*$")
_HOME_ATTR = re.compile(r"^    ([a-z_]+):\s*(.*?)\s*$")


def _home_unquote(value):
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def _parse_home_context(text):
    """Strict parse of the live-context text into entity dicts.

    Anything that does not match the observed block shape is dropped,
    never guessed: a header line, then ``- names:`` blocks with
    domain/state/areas and an attributes mapping. Only the fields the
    collector whitelists are read; every other attribute is ignored.
    """
    entities, current, in_attributes = [], None, False
    for line in text.splitlines():
        if line.startswith("- names:"):
            current = {"name": _home_unquote(line[len("- names:"):].strip())}
            entities.append(current)
            in_attributes = False
            continue
        if current is None:
            continue
        attr = _HOME_ATTR.match(line)
        if in_attributes and attr:
            if attr.group(1) in ("device_class", "unit_of_measurement"):
                current[attr.group(1)] = _home_unquote(attr.group(2))
            continue
        field = _HOME_FIELD.match(line)
        if not field:
            in_attributes = False
            continue
        key, value = field.group(1), _home_unquote(field.group(2))
        in_attributes = key == "attributes"
        if key in ("domain", "state", "areas"):
            current[key] = value
    return entities


def collect_home(provider, tool, arguments, *, call, authorize, now):
    """One bounded Home Assistant live-context read (seed records only).

    The server's other tools are write/intent tools and are never
    registered: the native reader restricts registration to the single
    live-context tool, and this adapter always sends the fixed domain
    allowlist, so person/device_tracker/camera/lock/alarm/media state
    is not even requested. Rows are relevance-bounded locally
    (weather/climate, binary sensors, and sensors with an allowlisted
    device class), capped at ``limit``, and unknown/unavailable states
    are dropped. The payload carries no per-entity timestamp, so
    freshness is the collection time with a short expiry: a stale
    sensor can never pose as fresh activity in a later edition.
    """
    if provider != "home-assistant-mcp" or tool not in ("home_get_states",
                                                        _HOME_TOOL):
        raise ValueError("unsupported home binding")
    limit = arguments.get("limit")
    if type(limit) is not int or not 1 <= limit <= mc.MAX_RECORDS_PER_FETCH:
        raise ValueError("invalid home limit")
    if authorize("home", provider) is not True:
        raise PermissionError("home grant unavailable")
    payload = call(_HOME_SERVER, _HOME_TOOL,
                   dict(domain=list(_HOME_DOMAINS)))
    # The tool returns {"result": "<text>"}; accept that or bare text.
    text = payload.get("result") if type(payload) is dict else payload
    if type(text) is not str or len(text) > _HOME_MAX_TEXT:
        raise ValueError("invalid Home Assistant payload")
    entities = _parse_home_context(text)
    collected = now.astimezone(timezone.utc)
    stamp = collected.isoformat(timespec="seconds").replace("+00:00", "Z")
    expires = (collected + timedelta(hours=_HOME_FRESH_HOURS)).isoformat(
        timespec="seconds").replace("+00:00", "Z")
    ranked = []
    rejected = 0
    for entity in entities:
        domain = entity.get("domain", "")
        name = mc._clean(entity.get("name"), 80)
        state = mc._clean(entity.get("state"), 80)
        if (domain not in _HOME_DOMAINS or not name or not state
                or state.casefold() in ("unknown", "unavailable", "none")):
            rejected += 1
            continue
        if domain == "sensor" and entity.get("device_class") \
                not in _HOME_DEVICE_CLASSES:
            rejected += 1
            continue
        unit = mc._clean(entity.get("unit_of_measurement"), 20)
        key = _native_id(domain, name)
        if not key:
            rejected += 1
            continue
        ranked.append((_HOME_DOMAINS.index(domain), name.casefold(), dict(
            id=key, name=name,
            state=state + (" " + unit if unit else ""),
            area=mc._clean(entity.get("areas"), 80),
            source_time=stamp, expires_at=expires)))
    ranked.sort(key=lambda item: (item[0], item[1]))
    rows, seen = [], set()
    for _, _, row in ranked:
        if row["id"] in seen:
            rejected += 1
            continue
        seen.add(row["id"])
        rows.append(row)
    partial = len(rows) > limit
    return mc.NormalizedPage(tuple(rows[:limit]), len(entities),
                             rejected, partial)
