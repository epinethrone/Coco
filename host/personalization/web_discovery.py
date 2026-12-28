"""Generic web-search discovery: the live call site.

Publisher feeds cover fixed registry endpoints; this module is the
generic half: privacy-safe planned queries executed through the
host's already-configured Hermes ``web_search``/``web_extract``
tools. No new provider, account or paid API is introduced -- the
search backend is whatever the owner already configured for Hermes
itself, and discovery runs only under an explicit web-discovery
grant (provider ``web-search``) created by the local admin.

Safety, in order:
- Queries come only from ``feed_discovery.plan_queries`` over
  signal-derived taste nodes, and every query is re-checked here:
  a subject that is private by the Dutch+English rules
  (``subject_is_private``) is never sent, even if a future planner
  regression produced it. Raw conversation text, names, identifiers
  and private circumstances never reach the backend.
- Retrieved content is untrusted data. Candidates must pass
  ``feed_discovery.validate_candidate`` (https provenance, verified
  publication date, injection fixtures fail closed) inside
  ``collect_discovery`` before they can become evidence. The
  configured search backend currently returns no publication
  dates, so an otherwise-valid undated result is dated only from
  structured publication metadata (JSON-LD/OpenGraph/<time>): first
  by trusted-outlet dating (trusted_dating -- bounded metadata-only
  fetch, reviewed allowlist only, owner-authorised), otherwise by
  bounded extract. A date mentioned inside a snippet or page prose
  is not a publication date and is never promoted into one, and a
  page with no structured date stays ``missing_date``. A
  non-allowlisted page is never fetched directly.
- Extract runs only on candidates that already validate or whose
  sole defect is the missing date, bounded in count and characters
  (discovery_adapter); injected extract content drops the candidate.
- Candidates are typed by query intent (programme/opportunity/
  official_notice/...), never generic ``news``: composition only
  publishes news from the fixed publisher channels, so generic news
  ingested and then silently never published.
"""
import asyncio
import json

from personalization import feed_discovery, specificity

PROVIDER = "web-search"
_MAX_EXTRACT_CHARS = 4000


def _hermes_search(query, limit):
    """One bounded call to the host's configured web_search tool."""
    from tools.web_tools import web_search_tool
    raw = web_search_tool(query, limit=max(1, min(int(limit), 8)))
    if type(raw) is not str or len(raw) > 256 * 1024:
        raise ValueError("invalid web_search result")
    data = json.loads(raw)
    if type(data) is not dict or data.get("success") is not True:
        raise ValueError("web_search unavailable")
    web = (data.get("data") or {}).get("web")
    if type(web) is not list:
        raise ValueError("invalid web_search payload")
    return [row for row in web if type(row) is dict]


def _hermes_extract(url):
    """Bounded web_extract for one already-validated URL."""
    from tools.web_tools import web_extract_tool
    raw = asyncio.run(web_extract_tool(
        [url], char_limit=_MAX_EXTRACT_CHARS))
    if type(raw) is not str or len(raw) > 256 * 1024:
        raise ValueError("invalid web_extract result")
    data = json.loads(raw)
    results = data.get("results") if type(data) is dict else None
    if type(results) is not list or not results \
            or type(results[0]) is not dict or results[0].get("error"):
        raise ValueError("web_extract unavailable")
    page = {"text": results[0].get("content") or ""}
    # Preserve any structured publication metadata the backend does
    # return, bounded to known date keys; discovery_adapter decides
    # what counts as a date. Nothing else from the result is trusted.
    for key in ("published_ms", "published_at", "publishedDate",
                "datePublished", "pubDate", "date", "published",
                "timestamp", "created_at", "updated_at", "metadata"):
        value = results[0].get(key)
        if type(value) in (str, int, float, dict):
            page[key] = value
    return page


def guarded_search(search):
    """Wrap a search callable with the final query-privacy gate.

    The subject is the part after the planner's template colon (or
    the whole query); if it is private by the Dutch+English rules
    the query is dropped locally and the backend never sees it.
    """
    def run(query, limit):
        subject = query.rsplit(": ", 1)[-1] if ": " in query else query
        # Reviewed site: scopes are registry data, not private
        # material; anything else site:-shaped stays and fails.
        if feed_discovery.subject_is_private(
                feed_discovery.strip_site_scopes(subject)):
            return []
        return search(query, limit)
    return run


def collect(store, grant, *, search=None, extract=None, now_ms=None,
            trusted_date=None):
    """One bounded generic-discovery edition under the web grant.

    Mirrors publisher_feeds.collect's profile construction: signals
    come only from already-authorized local evidence (web records
    never create signals), taste/feedback nodes join the profile,
    and nothing is planned -- hence nothing is searched -- when the
    owner has no queryable signals.
    """
    from . import feedback, generation
    from .generation_pipeline import collect_discovery
    from .coco_worker import require
    from .publisher_feeds import check_grant
    require(grant["adapter_id"] == "web-discovery"
            and grant["provider_id"] == PROVIDER, "forbidden")
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        current, now = generation._context(db, store.current_scope(db))
        check_grant(db, current, grant, now)
        taste = feedback.taste_profile(db, current, now_ms=now)
        past = feedback.past_post_texts(db)
        local = [e for e in generation._select_evidence(
            db, current, now, surface="feed",
            max_records=200, max_bytes=256 * 1024) if not e.get("web")]
        learned = generation.learned_interests(db, now, taste)
    signals = specificity.extract_signals(local, now_ms=now)
    profile = specificity.profile_from_signals(signals)
    profile.nodes.extend(taste.nodes)
    # Interest profile is the primary discovery engine: top interests
    # plan continuous discovery every edition, seed-joins keep a
    # minority share (collect_discovery enforces the split).
    _s, interests, _t = generation.interest_basis(
        None, None, local, now, taste=taste, learned=learned)
    return collect_discovery(
        store, grant, profile,
        search=guarded_search(search or _hermes_search),
        extract=extract if extract is not None else _hermes_extract,
        # Wider, deeper pool: 12 queries (interest primaries + second
        # flavours + localised forms + seed minority) x 8
        # results, all validated, at most 24 picked. Fresh interest
        # material was already published by the time the same single
        # flavour re-ran, so survivors were generic; depth per
        # interest is what keeps fresh interest candidates in pool.
        config=feed_discovery.DiscoveryConfig(
            max_queries=12, max_candidates=24, max_per_query=8),
        discovery_seconds=80,
        now_ms=now_ms if now_ms is not None else now,
        past_posts=past, signals=signals, trusted_date=trusted_date,
        interests=interests)
