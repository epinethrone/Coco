"""Bounded iPhone HealthKit aggregate ingestion for the Feed.

Health lives on the owner's iPhone, not in any server account: Coco
reads HealthKit on-device (CocoLocalFeedCollector, steps today) and
syncs one small aggregate payload to the host. This module is the
host-side contract for that payload. It validates strictly, enforces
freshness, and emits seed rows in the shape the existing health
extractor consumes -- never raw samples, never publishable copy.

Payload (version 1), produced by the app's payload encoder:

    {"version": 1,
     "collected_at": "<ISO-8601 with offset>",
     "window_start": "<ISO-8601 with offset>",
     "window_end": "<ISO-8601 with offset>",
     "metrics": [{"metric": "steps", "value": 8123,
                  "unit": "count", "period": "today"}]}

Freshness: the phone lease is 10 minutes, so a payload older than
15 minutes at ingest is stale and rejected whole (the previous
evidence stands; absence never withdraws it). A collected_at more
than a minute in the future is rejected as a broken clock. Rows
expire 12 hours after collection so yesterday's step count can
never pose as today's activity.

Only metrics the app already reads on-device are allowlisted.
Adding a metric is a deliberate two-sided change (app read type +
this table), never a payload-driven widening.
"""
from datetime import datetime, timedelta, timezone
import hashlib
import json

from personalization import mcp_collectors as mc

PROVIDER = "iphone-device"
VERSION = 1
MAX_PAYLOAD_CHARS = 8 * 1024
MAX_AGE = timedelta(minutes=15)
MAX_FUTURE_SKEW = timedelta(minutes=1)
MAX_WINDOW = timedelta(hours=48)
ROW_TTL = timedelta(hours=12)

# metric -> (unit, period, max plausible value). Aggregates only.
METRICS = {
    "steps": ("count", "today", 200_000),
}


def _stamp(value):
    if type(value) is not str or len(value) > 40:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.utcoffset() is None:
        return None
    return parsed.astimezone(timezone.utc)


def _iso(moment):
    return moment.isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_payload(payload, *, now):
    """Validate one device payload -> NormalizedPage of seed rows.

    Raises ValueError on any structural or freshness violation; the
    caller treats that as unavailable and preserves last evidence.
    """
    if type(payload) is str:
        if len(payload) > MAX_PAYLOAD_CHARS:
            raise ValueError("device health payload too large")
        payload = json.loads(payload)
    if type(payload) is not dict or set(payload) != {
            "version", "collected_at", "window_start", "window_end",
            "metrics"}:
        raise ValueError("invalid device health payload")
    if payload["version"] != VERSION:
        raise ValueError("unsupported device health version")
    collected = _stamp(payload["collected_at"])
    start = _stamp(payload["window_start"])
    end = _stamp(payload["window_end"])
    if collected is None or start is None or end is None:
        raise ValueError("invalid device health timestamps")
    now = now.astimezone(timezone.utc)
    if collected > now + MAX_FUTURE_SKEW:
        raise ValueError("device health collected in the future")
    if now - collected > MAX_AGE:
        raise ValueError("stale device health payload")
    if end < start or end - start > MAX_WINDOW or end > collected + MAX_FUTURE_SKEW:
        raise ValueError("invalid device health window")
    metrics = payload["metrics"]
    if type(metrics) is not list or not 1 <= len(metrics) <= len(METRICS):
        raise ValueError("invalid device health metrics")
    rows, seen = [], set()
    for entry in metrics:
        if type(entry) is not dict or set(entry) != {
                "metric", "value", "unit", "period"}:
            raise ValueError("invalid device health metric")
        metric = entry["metric"]
        spec = METRICS.get(metric) if type(metric) is str else None
        value = entry["value"]
        if (spec is None or metric in seen
                or entry["unit"] != spec[0] or entry["period"] != spec[1]
                or type(value) not in (int, float)
                or isinstance(value, bool)
                or not 0 <= value <= spec[2]):
            raise ValueError("invalid device health metric value")
        seen.add(metric)
        # One row per metric per local day window: re-syncs revise the
        # same record instead of piling up near-duplicates.
        native = "%s:%s" % (metric, start.date().isoformat())
        rows.append(dict(
            id=hashlib.sha256(native.encode()).hexdigest(),
            metric=metric, value=value, unit=spec[0], period=spec[1],
            date=start.date().isoformat(),
            source_time=_iso(collected),
            expires_at=_iso(collected + ROW_TTL)))
    return mc.NormalizedPage(tuple(rows), len(metrics), 0, False)


def ingest(store, grant, payload, *, now=None):
    """Grant-gated ingest through the existing MCP collection path.

    The payload is validated before any grant check result is acted
    on, and collection re-checks the live grant immediately before
    ingest exactly like the server-side families. Returns the
    collect_mcp summary (counts/status only).
    """
    from . import generation_pipeline as pipe
    now = now or datetime.now(timezone.utc)
    page = parse_payload(payload, now=now)
    return pipe.collect_mcp(
        store, grant, "health", PROVIDER,
        lambda provider, tool, arguments: page,
        limit=len(page.rows),
        now_ms=int(now.timestamp() * 1000))
