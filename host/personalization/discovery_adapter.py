"""Host-process discovery retriever adapter boundary (Feed, authorized).

This module is everything up to the one integration point this repo does
not contain: invoking Hermes' own ``web_search``/``web_extract`` tools.
No code in this repo can call another Hermes tool — the host-extension
plugin registers a model-called tool, the personalization worker is a
sandboxed local-inference program with no tools, and ``coco_adaptation``
states "No tool invocation or inference". Inventing a ``ctx.call_tool``
API would be fabrication, so the adapter takes two injected callables
that the Hermes host process supplies:

- ``search(query, limit)`` wrapping the read-only ``web_search`` tool
  (Hermes ``search``/``safe`` bundle only — never file, terminal,
  browser or code tools, never credentials), returning raw result
  mappings (title/snippet/url/publisher/date, in whatever spelling the
  configured provider uses);
- optional trusted publication dating through the exact-outlet, per-hop
  checked metadata transport; generic ``web_extract`` is not used.

Everything returned is untrusted data. Raw results are parsed strictly
(typed fields, length caps, markup stripped), then must pass
``feed_discovery.validate_candidate`` (provenance, https-only,
freshness, injection fixtures fail closed) before they can become
grant-bound evidence via ``generation_pipeline.collect_discovery``.
Queries come only from ``feed_discovery.plan_queries`` (minimised
taste-node templates, never raw conversation text or identifiers).

Model inheritance: this adapter makes zero model calls. Composition
beyond on-device inherits the main Hermes model the host already has
configured (``feed_discovery.ModelInheritance``, max 1 call/edition);
the host passes its provider/model identity through that config. No
provider is selected or switched here, and ``enabled=False`` in
``DiscoveryConfig`` turns discovery off with an honest local-only feed.
"""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import html
import inspect
from itertools import islice
import time
from email.utils import parsedate_to_datetime
import re
from datetime import datetime, timezone
from urllib.parse import urlparse

from personalization import feed_discovery

MAX_TITLE = 160
MAX_SUMMARY = 1200
MAX_PUBLISHER = 120
_MARKUP = re.compile(r"<[^>]{0,200}>")
_WS = re.compile(r"\s+")


class PublisherEntry(dict):
    """Host-owned output of the fixed RSS/Atom parser, not a search mapping."""


@dataclass
class PublisherCandidate(feed_discovery.DiscoveryCandidate):
    date_proof: str = ""


def publisher_date_provenance(candidate):
    """Persist parser-owned date evidence; raw search fields never supply it."""
    return ("\nDate proof: " + candidate.date_proof
            if isinstance(candidate, PublisherCandidate) else "")


def _clean(value, limit):
    if type(value) is not str:
        return ""
    text = _WS.sub(" ", html.unescape(_MARKUP.sub(" ", value))).strip()
    return text[:limit].strip()


def _date_value_ms(value):
    """Epoch ms from one structured date value; 0 when unparseable."""
    if type(value) is int and 0 < value < 32_503_680_000_000:
        # Seconds vs milliseconds: both are plausible provider output.
        return value if value > 10_000_000_000 else value * 1000
    if type(value) is float and 0 < value < 32_503_680_000_000:
        return int(value if value > 10_000_000_000 else value * 1000)
    if type(value) is str and 8 <= len(value.strip()) <= 64:
        text = value.strip()
        try:
            parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        except ValueError:
            try:
                parsed = parsedate_to_datetime(text)
            except (TypeError, ValueError, OverflowError):
                return 0
        if parsed is None:
            return 0
        if parsed.tzinfo is None:
            # A bare date (2026-12-01) is a publication day, read as
            # its UTC start: conservative (never fresher than the
            # publisher's own day), like the publisher path-date rule.
            if "T" not in text and " " not in text:
                parsed = parsed.replace(tzinfo=timezone.utc)
            else:
                return 0    # naive datetime: no zone, do not guess
        return int(parsed.timestamp() * 1000)
    return 0


def parse_search_results(results, *, topics=(), category="news", publisher_channel=None,
                         limit=4):
    """Raw web_search mappings -> DiscoveryCandidates (unvalidated).

    Non-mapping entries and entries without a usable title/url are
    dropped here; everything else is left for validate_candidate so
    rejection reasons stay in one place. Bounded by ``limit``.
    """
    candidates = []
    if results is None:
        return candidates
    for raw in islice(results, max(0, limit)):
        if type(raw) is not (PublisherEntry if publisher_channel else dict):
            continue
        headline = _clean(raw.get("title") or raw.get("headline"),
                          MAX_TITLE)
        summary = _clean(raw.get("snippet") or raw.get("summary")
                         or raw.get("description") or raw.get("excerpt"),
                         MAX_SUMMARY)
        url = raw.get("url") or raw.get("link") or ""
        url = url.strip() if type(url) is str and len(url) <= 2048 else ""
        if not headline or not url:
            continue
        publisher = _clean(raw.get("publisher") or raw.get("source")
                           or raw.get("site") or raw.get("domain"),
                           MAX_PUBLISHER)
        if not publisher:
            # Provenance fallback: the host that served the page.
            try:
                publisher = (urlparse(url).hostname or "")[:MAX_PUBLISHER]
            except ValueError:
                continue
        # Thumbnail URL only, under whichever spelling the provider
        # used; validate_candidate rejects an invalid one (https,
        # credentials/private host, length, image extension).
        image_url = raw.get("image_url") or raw.get("image") \
            or raw.get("thumbnail") or ""
        image_url = image_url.strip() if type(image_url) is str else ""
        published_ms = 0
        fields = {}
        candidate_type = feed_discovery.DiscoveryCandidate
        if publisher_channel is not None:
            from .publisher_feeds import CHANNELS, allowed, publisher_date_ms
            endpoint, name, _ = CHANNELS[publisher_channel]
            if publisher != name or not allowed(url, endpoint):
                continue
            proof = raw.get("date_proof", "")
            published_ms = publisher_date_ms(publisher_channel, url, proof)
            if not published_ms or published_ms != raw.get("published_ms"):
                continue
            fields['date_proof'] = proof
            candidate_type = PublisherCandidate
        candidates.append(candidate_type(
            headline=headline, summary=summary, url=url,
            publisher=publisher, published_ms=published_ms,
            category=category, topics=tuple(topics),
            image_url=image_url, **fields))
    return candidates


def _dating_ms(result, now_ms, category):
    """(ms, kind) from a trusted_date result, (0, "") when undated."""
    if result is None:
        return 0, ""
    try:
        ms, kind = result.date(now_ms, category=category) \
            if hasattr(result, "date") else result
    except Exception:
        return 0, ""
    if type(ms) is int and 0 < ms <= now_ms and kind == "published":
        return ms, kind
    return 0, ""


def make_retriever(search, extract=None, *, category="news",
                   max_extracts=12, max_missing_date_extracts=4,
                   category_for=None,
                   trusted_date=None, trusted_url=None,
                   max_trusted_fetches=12):
    """Build a search-only retriever with exact-outlet publication dating.

    Search returns untrusted snippets; its date fields never establish
    freshness. Only the bounded trusted metadata transport may fetch pages.
    The extract arguments remain for caller compatibility but are unused:
    a generic extractor cannot enforce this allowlist on redirect hops.
    """
    # Keep rejection branches visible in the discovery funnel.
    trusted_stats = {"attempted": 0, "dated": 0, "undated": 0,
                     "eligible": 0, "not_allowlisted": 0,
                     "other_defect": 0, "cap_skipped": 0,
                     "deadline_skipped": 0, "cache_hits": 0,
                     "extracts": 0, "extract_deadline_skipped": 0}
    trusted_cache = {}          # url -> raw dating result; 1 fetch/edition
    # Production fetch_publication_date accepts a per-fetch deadline;
    # test fakes may not. Pass it only where supported.
    _trusted_takes_deadline = False
    if trusted_date is not None:
        try:
            _trusted_takes_deadline = "deadline_seconds" in \
                inspect.signature(trusted_date).parameters
        except (TypeError, ValueError):
            _trusted_takes_deadline = False

    def _deadline_left():
        deadline = getattr(retriever, "deadline", None)
        return None if deadline is None else deadline - time.monotonic()

    def _date_one(url, now_ms):
        left = _deadline_left()
        if left is not None and left < 0.1:
            return None
        kwargs = {}
        if _trusted_takes_deadline and left is not None:
            kwargs["deadline_seconds"] = max(0.5, min(8.0, left))
        try:
            return trusted_date(url, now_ms=now_ms, **kwargs)
        except Exception:
            return None

    def retriever(query, limit):
        topics = (feed_discovery.strip_site_scopes(
            query.rsplit(": ", 1)[-1]),) if ": " in query else ()
        kind = category_for(query) if category_for else category
        publisher_channel = None
        if query in retriever.publisher_queries:
            from .publisher_feeds import CHANNELS
            publisher_channel = query.rsplit(": ", 1)[-1]
            if publisher_channel not in CHANNELS:
                return []
        candidates = parse_search_results(
            search(query, limit), topics=topics, category=kind,
            publisher_channel=publisher_channel, limit=limit)
        if publisher_channel is not None:
            return candidates  # a verified feed item never triggers page dating
        now_ms = getattr(retriever, "now_ms", None)
        if now_ms is None or trusted_date is None or trusted_url is None:
            return candidates
        eligible = []
        for candidate in candidates:
            reason = feed_discovery.validate_candidate(
                candidate, now_ms=now_ms, require_date=False)
            if reason:
                trusted_stats["other_defect"] += 1
                continue
            trusted_stats["eligible"] += 1
            eligible.append(candidate)
        # Trusted-outlet dating for ALL eligible allowlisted
        # candidates in this batch, in parallel (bounded workers,
        # bounded total fetches, stage deadline): serial dating at
        # up to 8s a page was itself a reason later queries and the
        # model stage starved. Allowlist default-deny is unchanged:
        # a non-allowlisted URL is never fetched, only counted.
        if eligible:
            to_fetch = []
            from .trusted_dating import is_trusted_url
            for candidate in eligible:
                if not is_trusted_url(candidate.url) or not trusted_url(candidate.url):
                    trusted_stats["not_allowlisted"] += 1
                elif candidate.url in trusted_cache:
                    trusted_stats["cache_hits"] += 1
                elif candidate.url not in to_fetch:
                    to_fetch.append(candidate.url)
            room = max(0, max_trusted_fetches
                       - trusted_stats["attempted"])
            if len(to_fetch) > room:
                trusted_stats["cap_skipped"] += len(to_fetch) - room
                to_fetch = to_fetch[:room]
            left = _deadline_left()
            if to_fetch and left is not None and left < 1.0:
                trusted_stats["deadline_skipped"] += len(to_fetch)
                to_fetch = []
            if to_fetch:
                trusted_stats["attempted"] += len(to_fetch)
                with ThreadPoolExecutor(
                        max_workers=min(4, len(to_fetch))) as pool:
                    results = list(pool.map(
                        lambda url: _date_one(url, now_ms), to_fetch))
                first_category = {}
                for candidate in eligible:
                    first_category.setdefault(candidate.url,
                                              candidate.category)
                for url, result in zip(to_fetch, results):
                    trusted_cache[url] = result
                    ms, kind = _dating_ms(
                        result, now_ms, first_category.get(url, ""))
                    trusted_stats["dated" if ms else "undated"] += 1
            for candidate in eligible:
                if candidate.url in trusted_cache:
                    ms, kind = _dating_ms(
                        trusted_cache[candidate.url], now_ms,
                        candidate.category)
                    if ms:
                        candidate.published_ms = ms
                        candidate.date_kind = kind
        return candidates

    retriever.publisher_queries = frozenset()  # set only on the fixed-channel path
    retriever.trusted_stats = trusted_stats
    return retriever
