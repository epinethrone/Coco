"""Grant-scoped collection, local generation and publication orchestration.

Composes existing reviewed modules only:
- collection: personalization.collector_primitives (CollectionAccess,
  enroll_root, collect_documents, collect_memory, safe_text) authorized by
  ScopeStore.collector_authorized + generation.registry_check;
- recipes: personalization.feed_recipe (INSTRUCTIONS, output_schema,
  validate_items) and personalization.ideas_recipe (INSTRUCTIONS,
  output_schema) for the model request and output validation;
- inference: generation_runtime.run_local (authorized local runtime only);
- persistence: generation (ledgers, ports) and publication.publish.

Transaction shape (gates doc "Generation"): snapshot + lease in one short
host_operation; inference outside any DB lock; validation, revalidation of
lease/authority/evidence and the atomic publish in one host_operation;
failures recorded in a separate host_operation. Nothing here mounts a route,
schedules work, reads live data on its own, or calls a remote provider.
"""
import hashlib
import json
import re
import unicodedata
from collections import Counter
from dataclasses import dataclass
from datetime import datetime, timezone

from jsonschema import Draft202012Validator

from personalization import collector_primitives as collector
from personalization import (feed_algorithm, feed_discovery, feed_recipe,
                             ideas_recipe, mcp_collectors, specificity)
from personalization import evidence_bundles, feed_semantics
from personalization import interest_profile
from personalization import (context_reconciliation, context_tiers,
                             conversation_signals, personal_context,
                             personal_relationships)

from .coco_worker import Denied, require, new_id, stamp, timestamp_ms
from . import collector_adapters, discovery_adapter
from . import feed_instructions
from . import feedback as fb
from . import generation as gen
from . import publication as pub
from .generation_runtime import InferenceFailure, run_local
from . import public_writer

MAX_ITEMS = 8   # ADR-072 <= 8 candidates per run
FEED_LIMITS = dict(title=160, body=8000, why=specificity.WHY_MAX)
_FORBIDDEN = pub._FORBIDDEN_CHARS


# --- collection -------------------------------------------------------------

def conservative_classify(_native_key, _text):
    """Default trusted classification: everything is personal (never offline)."""
    return "personal"


def _access(store, scope, grant, classify, seconds):
    def authorize(s, g, operation, native_key, sensitivity):
        return store.collector_authorized(s, g, operation, native_key, sensitivity,
                                          registry_check=gen.registry_check)
    return collector.CollectionAccess(scope, grant, authorize, classify, seconds=seconds)


def bind_root(store, grant, absolute, kind, *, admin_allowed, verify_local,
              classify=conservative_classify):
    """Local-admin root enrollment: collector RootBinding + ledger registration."""
    scope = store.worker_scope()
    access = _access(store, scope, grant, classify, 30)
    root = collector.enroll_root(access, absolute, kind, admin_allowed)
    with store.host_operation(scope) as db:
        gen.register_root(db, store.current_scope(db), grant, kind, root.identity, verify_local=verify_local)
    return root


_PRESERVE_STATUSES = frozenset(
    ("transient_error", "unavailable", "permanent_error"))


def _ingest_or_preserve(store, scope, access, observation, *,
                        preserve_on_failure):
    """Commit an observation, or keep last evidence on fetch failure.

    A transient/unavailable/permanent read failure with no records is
    not evidence the source emptied: with preserve_on_failure the
    previous records stay current and the honest failure status is
    reported. Policy exclusions (disabled/revoked) are not failures
    and still ingest their withdrawals.
    """
    failed_reads = observation.status in _PRESERVE_STATUSES or (
        observation.status == "partial" and observation.withheld
        and not observation.withdrawals)
    if preserve_on_failure and not observation.records \
            and failed_reads:
        return dict(inserted=0, revised=0, unchanged=0, rejected=0,
                    withdrawn=0, withheld=0, status=observation.status,
                    preserved=True)
    with store.host_operation(scope) as db:
        counts = gen.ingest_observation(
            db, store.current_scope(db), access, observation,
            safe_text=collector.safe_text)
    return dict(counts, status=observation.status, preserved=False)


def collect_documents(store, grant, root, category, keys, *, resolve_path,
                      classify=conservative_classify, seconds=30,
                      preserve_on_failure=False):
    """Bounded selected-document collection outside the DB lock, then commit."""
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        previous = gen.previous_keys(db, store.current_scope(db), grant, ("document",))
    access = _access(store, scope, grant, classify, seconds)
    if category == collector.PROJECT_INDEX_CATEGORY:
        try:
            observation = collector.collect_project_index(
                access, root, tuple(keys), resolve_path=resolve_path, previous_keys=previous)
        except collector.ReadFailure:
            access.require()
            if not preserve_on_failure:
                raise
            observation = collector.LocalObservation((), (), (), "unavailable", "project_index_unavailable",
                                                     None, 0, 0)
    else:
        observation = collector.collect_documents(access, root, category, tuple(keys),
                                                  resolve_path=resolve_path, previous_keys=previous)
    return _ingest_or_preserve(store, scope, access, observation,
                               preserve_on_failure=preserve_on_failure)


def collect_memory(store, grant, root, category, *, enabled, classify=conservative_classify, seconds=30,
                   preserve_on_failure=False):
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        previous = gen.previous_keys(db, store.current_scope(db), grant, ("memory", category))
    access = _access(store, scope, grant, classify, seconds)
    observation = collector.collect_memory(access, root, category, enabled=enabled, previous_keys=previous)
    return _ingest_or_preserve(store, scope, access, observation,
                               preserve_on_failure=preserve_on_failure)


def bind_mcp_root(store, grant, kind, provider, *, verify_local):
    """Local-admin registration of an MCP collector root.

    The grant itself (source/adapter 'mcp-readonly'/provider/root,
    read+index+synthesize, personal sensitivity) is created by the
    host admin through ScopeStore.grant_verified, exactly like
    document/memory/web grants; this only registers the family root
    kind (mail/calendar/...) for that exact grant revision. Identity
    is a fixed marker: the provider connection lives in host config,
    never in the ledger.
    """
    require(kind in mcp_collectors.ROOT_KINDS, "forbidden")
    require(grant.get("adapter_id") == mcp_collectors.ADAPTER_ID
            and grant.get("provider_id") == provider, "forbidden")
    # Binding must resolve to a read-only tool before any root exists.
    mcp_collectors.resolve_binding(provider, kind)
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        return gen.register_root(db, store.current_scope(db), grant, kind,
                                 (0, 0, 0), verify_local=verify_local)


def _mcp_authorize(store, grant, kind, provider):
    """Grant check consulted immediately before every MCP fetch.

    Re-reads the live grant in a fresh host_operation: exact revision,
    active, current epoch, read+index+synthesize, personal sensitivity
    allowed, adapter/provider match, and the bound root kind is this
    family. Any mismatch is False, so the transport is never called
    for an ungranted, revoked or stale source.
    """
    def authorize(requested_kind, requested_provider):
        if (requested_kind, requested_provider) != (kind, provider):
            return False
        try:
            scope = store.worker_scope()
            with store.host_operation(scope) as db:
                current, now = gen._context(db, store.current_scope(db))
                live = gen._live_grant(
                    db, current, grant, now,
                    ("read", "index", "synthesize"))
                if live["adapter_id"] != mcp_collectors.ADAPTER_ID \
                        or live["provider_id"] != provider \
                        or "personal" not in live["allowed_sensitivity"]:
                    return False
                root = db.execute(
                    "SELECT kind FROM evidence_roots WHERE "
                    "root_binding_id=? AND grant_id=? AND grant_revision=?",
                    (live["root_binding_id"], live["id"],
                     live["revision"])).fetchone()
                return root is not None and root[0] == kind
        except Exception:
            return False
    return authorize


def collect_mcp(store, grant, kind, provider, transport, *,
                binding=None, limit=mcp_collectors.DEFAULT_LIMIT,
                now_ms=None, native_dispatch=False, native_read=None,
                live_authorize=None):
    """One bounded, grant-gated MCP collection into evidence.

    ``transport(provider, tool, arguments)`` is the host's injected
    read-only MCP caller (production: the installed server's read
    tools, bound by host config; tests: a fake). The grant is checked
    before the fetch and again at ingest. Ungranted returns
    status='ungranted' with the exact grant command and never calls
    the transport. Fetch failure returns status='unavailable' and
    ingests nothing, preserving last evidence. A successful fetch
    ingests bounded records as personal evidence; absence from a
    bounded recent view is not a deletion and withdraws nothing, but
    an explicit completed/cancelled resolution withdraws
    the matching evidence and retracts posts citing it.
    """
    bound_authorize = _mcp_authorize(store, grant, kind, provider)

    def authorize(kind, provider):
        return (bound_authorize(kind, provider) and
                (live_authorize is None or live_authorize(kind, provider) is True))

    if native_dispatch is True:
        read = collector_adapters.call_hermes_read if native_read is None else native_read

        def call(server, tool, args):
            return read(server, tool, args, authorized=lambda: authorize(kind, provider))

        def transport(source, tool, args):
            if kind == "contacts":
                return collector_adapters.collect_contacts(
                    source, tool, args, call=call, authorize=authorize)
            if kind == "notes":
                return collector_adapters.collect_notes(
                    source, tool, args, call=call, authorize=authorize)
            now = (datetime.now(timezone.utc) if now_ms is None else
                   datetime.fromtimestamp(now_ms / 1000, tz=timezone.utc))
            if kind == "messages":
                return collector_adapters.collect_messages(
                    source, tool, args, call=call, authorize=authorize, now=now)
            if kind == "mail":
                return collector_adapters.collect_mail(
                    source, tool, args, call=call, authorize=authorize, now=now)
            if kind in ("calendar", "reminders"):
                return collector_adapters.collect_agenda(
                    kind, source, tool, args, call=call, authorize=authorize,
                    now=now)
            if kind == "home":
                return collector_adapters.collect_home(
                    source, tool, args, call=call, authorize=authorize,
                    now=now)
            raise ValueError("native dispatch unavailable for %s" % kind)

    result = mcp_collectors.collect(
        kind, provider, transport, authorize, binding=binding,
        limit=limit, now_ms=now_ms)
    summary = dict(kind=kind, provider=provider, status=result.status,
                   records=len(result.records), fetched=result.fetched,
                   rejected=result.rejected, cues=len(result.cues),
                   resolved=len(result.resolved_keys),
                   preserved=result.status == "unavailable")
    if result.status == "ungranted":
        summary["grant_command"] = result.grant_command
        return summary
    if not result.records and not result.resolved_keys:
        return summary
    scope = store.worker_scope()
    access = _access(store, scope, grant, conservative_classify, 30)
    observation = collector.LocalObservation(
        tuple(result.records), tuple(result.resolved_keys), (),
        result.status,
        "mcp_readonly_collection", len(result.records), result.fetched,
        result.rejected)
    with store.host_operation(scope) as db:
        counts = gen.ingest_observation(
            db, store.current_scope(db), access, observation,
            safe_text=collector.safe_text)
    return dict(summary, counts=counts)


def collect_collectors(store, collectors, *, now_ms=None):
    """Bounded run over configured MCP collectors, failure-isolated.

    Each entry: dict(grant, kind, provider, transport[, binding,
    limit, native_dispatch]). An entry with grant=None is configured-but-ungranted: it
    is reported with its exact grant command and its transport is
    never called. One family's failure never blocks the others.
    Returns counts/status per source only, never evidence text.
    """
    require(type(collectors) in (list, tuple) and len(collectors) <= 16,
            "forbidden")
    summaries = []
    for entry in collectors:
        require(type(entry) is dict
                and set(entry) <= {"grant", "kind", "provider",
                                   "transport", "binding", "limit", "native_dispatch",
                                   "native_read"},
                "forbidden")
        kind, provider = entry["kind"], entry["provider"]
        if entry.get("grant") is None:
            summaries.append(dict(
                kind=kind, provider=provider, status="ungranted",
                records=0, fetched=0, rejected=0, cues=0, resolved=0,
                preserved=False,
                grant_command=mcp_collectors.grant_command(kind, provider)))
            continue
        try:
            summaries.append(collect_mcp(
                store, entry["grant"], kind, provider, entry["transport"],
                binding=entry.get("binding"),
                limit=entry.get("limit", mcp_collectors.DEFAULT_LIMIT),
                now_ms=now_ms, native_dispatch=entry.get("native_dispatch", False),
                native_read=entry.get("native_read")))
        except Exception:
            summaries.append(dict(
                kind=kind, provider=provider, status="unavailable",
                records=0, fetched=0, rejected=0, cues=0, resolved=0,
                preserved=True))
    return summaries


def granted_sources(store):
    """Already-granted sources (metadata/counts only) for the admin
    and the run script: which families can re-collect, and which
    configured families still need a grant."""
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        return gen.list_granted_sources(db, store.current_scope(db))


def recollect_granted(store, sources):
    """Re-collect already-granted memory/document sources, bounded.

    Each descriptor is host wiring for a source that already has a
    live grant and bound root -- nothing here creates a grant:
      memory:        dict(kind='memory', grant, root, category, enabled)
      document:      dict(kind='document', grant, root, category, keys,
                           resolve_path)
      conversations: dict(kind='conversations', grant, profile, read)
    ``root`` is the RootBinding from bind_root; ``resolve_path`` /
    ``enabled`` are the host's existing selected-file registry and
    per-store flag; ``profile`` / ``read`` are the host's native Hermes
    profile and read-only session transport. Refresh ingests
    revisions/withdrawals exactly as first collection; a fetch failure
    preserves last evidence and is reported with its honest status. One
    source's failure never blocks the others or the edition.
    """
    require(type(sources) in (list, tuple) and len(sources) <= 16,
            "forbidden")
    summaries = []
    for entry in sources:
        require(type(entry) is dict and entry.get("kind") in
                ("memory", "document", "conversations"), "forbidden")
        try:
            if entry["kind"] == "conversations":
                outcome = collect_conversations(
                    store, entry["grant"], entry["profile"], entry["read"],
                    preserve_on_failure=True)
            elif entry["root"] is None:
                raise collector.ReadFailure("root_unavailable")
            elif entry["kind"] == "memory":
                outcome = collect_memory(
                    store, entry["grant"], entry["root"],
                    entry["category"], enabled=entry["enabled"],
                    preserve_on_failure=True)
            else:
                outcome = collect_documents(
                    store, entry["grant"], entry["root"],
                    entry["category"], tuple(entry["keys"]),
                    resolve_path=entry["resolve_path"],
                    preserve_on_failure=True)
            summaries.append(dict(kind=entry["kind"],
                                  category=entry.get("category", ""), **outcome))
        except Exception:
            summaries.append(dict(
                kind=entry["kind"], category=entry.get("category", ""),
                status="unavailable", preserved=True, inserted=0,
                revised=0, unchanged=0, rejected=0, withdrawn=0,
                withheld=0))
    return summaries


def build_recollection(store, granted, registry, *, live_grant, enabled):
    """Build recollection descriptors for granted memory/document sources.

    ``granted`` is list_granted_sources output; ``registry`` maps each
    root_binding_id to its host wiring: {kind, root, category, files} for
    document and {kind, root, categories} for memory. ``live_grant`` returns
    the full grant wire for a grant_id; ``enabled`` is the per-store flag
    callable (category -> bool). Reopens only the exact previously enrolled
    filesystem identity; scheduled collection never registers a new root.
    Missing or replaced roots yield unavailable summaries without a read.
    """
    descriptors = []
    for source in granted:
        kind = source.get("root_kind")
        if kind not in ("memory", "document", "conversations"):
            continue
        if kind == "conversations":
            entry = registry.get(source.get("root_binding_id"))
            if (type(entry) is not dict or entry.get("kind") != kind
                    or not entry.get("read")
                    or source.get("adapter_id") != mcp_collectors.CONVERSATION_ADAPTER):
                continue
            grant = None
            try:
                grant = live_grant(source["grant_id"])
                if grant["revision"] != source["grant_revision"]:
                    raise collector.ReadFailure("root_grant_mismatch")
                scope = store.worker_scope()
                with store.host_operation(scope) as db:
                    current, now = gen._context(db, store.current_scope(db))
                    live = gen._live_grant(db, current, grant, now, ("read", "index"))
                    enrolled = db.execute(
                        "SELECT kind FROM evidence_roots "
                        "WHERE root_binding_id=? AND grant_id=? AND grant_revision=?",
                        (live["root_binding_id"], live["id"], live["revision"])).fetchone()
                    if not (enrolled and enrolled[0] == "conversations"):
                        raise collector.ReadFailure("root_unavailable")
            except Exception:
                # A disappeared or stale root must not block other sources.
                grant = None
            descriptors.append(dict(kind="conversations", grant=grant,
                                    profile=entry.get("profile", ""),
                                    read=entry["read"]))
            continue
        entry = registry.get(source.get("root_binding_id"))
        if (type(entry) is not dict or entry.get("kind") != kind
                or not entry.get("root") or source.get("adapter_id") != "local-files"):
            continue
        root = grant = None
        try:
            grant = live_grant(source["grant_id"])
            if grant["revision"] != source["grant_revision"]:
                raise collector.ReadFailure("root_grant_mismatch")
            scope = store.worker_scope()
            access = _access(store, scope, grant, conservative_classify, 30)
            candidate = collector.enroll_root(access, entry["root"], kind, lambda *_: True)
            with store.host_operation(scope) as db:
                current, now = gen._context(db, store.current_scope(db))
                live = gen._live_grant(db, current, grant, now, ("read", "index"))
                enrolled = db.execute(
                    "SELECT kind, identity_digest FROM evidence_roots "
                    "WHERE root_binding_id=? AND grant_id=? AND grant_revision=?",
                    (live["root_binding_id"], live["id"], live["revision"])).fetchone()
                if enrolled and tuple(enrolled) == (kind, gen._digest(list(candidate.identity))):
                    root = candidate
        except Exception:
            # A disappeared or stale root must not block other sources.
            pass
        if kind == "memory":
            for category in entry.get("categories", ()):
                descriptors.append(dict(kind="memory", grant=grant, root=root,
                                        category=category, enabled=enabled))
        else:
            files = entry.get("files") or {}
            descriptors.append(dict(
                kind="document", grant=grant, root=root,
                category=entry.get("category", ""),
                keys=tuple(files),
                resolve_path=lambda key, _files=files: _files.get(key[-1])))
    return descriptors


def bind_web_discovery(store, grant, *, verify_local):
    """Local-admin registration of the web-discovery evidence root.

    The grant itself (source/adapter/provider/root, read+index+synthesize,
    ordinary sensitivity) is created by the host admin through
    ScopeStore.grant_verified, exactly like document/memory grants; this
    only registers the 'web' root kind for that exact grant revision.
    Identity is a fixed marker: there is no filesystem root to bind, and
    the stored digest is over grant/root/kind details via verify_local.
    """
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        return gen.register_root(db, store.current_scope(db), grant, "web",
                                 (0, 0, 0), verify_local=verify_local)


def bind_conversations(store, grant, *, verify_local):
    """Local-admin registration of the conversation evidence root.

    The grant itself (source/adapter 'native-sessions'/provider/root,
    read+index+synthesize, personal sensitivity) is created by the host
    admin through ScopeStore.grant_verified, exactly like document/memory
    grants; this only registers the 'conversations' root kind for that
    exact grant revision. Identity is a fixed marker: the Hermes read-only
    session transport and native profile live in host config, never in the
    ledger.
    """
    require(grant.get("adapter_id") == mcp_collectors.CONVERSATION_ADAPTER,
            "forbidden")
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        return gen.register_root(db, store.current_scope(db), grant,
                                 "conversations", (0, 0, 0),
                                 verify_local=verify_local)


def collect_conversations(store, grant, profile, read, *,
                          classify=conservative_classify, seconds=30,
                          preserve_on_failure=False):
    """Read verified owner conversations and ingest as grant-bound evidence.

    ``read`` is the trusted Hermes read-only transport: read.get(path,
    query, max_bytes, deadline) -> (status, JSON), plus read.lineage and
    read.sessions for verified_lineage. ``profile`` is the exact native
    Hermes profile. Collection runs outside the DB lock; each eligible
    user/assistant message ingests as 'conversations' evidence (personal
    sensitivity, role/timestamp/content preserved) in one host_operation,
    so composition cites it exactly like local evidence and revocation
    retracts it the same way. A fetch failure preserves last evidence.
    """
    scope = store.worker_scope()
    access = _access(store, scope, grant, classify, seconds)
    try:
        observation = collector.collect_conversations(access, read, profile)
    except collector.ReadFailure:
        access.require()
        if not preserve_on_failure:
            raise
        observation = collector.LocalObservation(
            (), (), (), "unavailable", "conversation_unavailable", None, 0, 0)
    return _ingest_or_preserve(store, scope, access, observation,
                               preserve_on_failure=preserve_on_failure)


def collect_discovery(store, grant, profile, brief="", *, search=None,
                      extract=None, config=feed_discovery.DiscoveryConfig(),
                      model=feed_discovery.ModelInheritance(), now_ms=None,
                      past_posts=(), signals=(), broad_labels=(),
                      planning_profile=None, trusted_date=None,
                      discovery_seconds=55, interests=()):
    """One bounded discovery edition: plan, retrieve, validate, ingest.

    ``search``/``extract`` are the Hermes host process's read-only
    web_search/web_extract wrappers (see discovery_adapter for the exact
    boundary this repo cannot cross itself). Retrieval runs outside any
    DB lock; validated candidates ingest as grant-bound 'web' evidence
    (ordinary sensitivity, provenance URL/publisher/date in the record
    text, content-hash revision via the ledger) in one host_operation,
    so composition cites them exactly like local evidence and source
    revocation retracts them the same way.

    Disabled config, no retriever, nothing to plan, or retriever failure
    returns mode='local_only' and ingests nothing — the feed composes
    from authorized local evidence without pretending otherwise. This
    makes zero model calls; composition inheritance is bounded by
    ``model`` (max 1 call/edition, host-configured provider/model).

    ``trusted_date``: None (default) enables trusted-outlet dating
    (trusted_dating: bounded metadata-only fetch for sole-defect
    undated candidates on the reviewed outlet allowlist, the fix
    for the backend stripping publication dates); False disables
    it; a callable overrides it (tests). It runs under the same
    grant check as search/extract above -- no grant, no fetch.
    """
    import time as _time
    now = int(now_ms if now_ms is not None else _time.time() * 1000)
    result = dict(mode="local_only", queries=0, candidates=0, rejected={},
                  counts=None, model_wired=model.wired,
                  provider_id=model.provider_id, model_id=model.model_id,
                  max_model_calls=model.max_model_calls_per_edition)
    if search is None or not config.enabled:
        return result
    from .publisher_feeds import check_grant
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        current, observed = gen._context(db, store.current_scope(db))
        check_grant(db, current, grant, observed)
    # Generic web discovery types candidates by query intent;
    # publisher collection (planning_profile set) keeps fixed-channel
    # news. Generic "news" would ingest and then never publish:
    # composition only serves news from the publisher channels.
    from . import trusted_dating
    retriever = discovery_adapter.make_retriever(
        search, extract, max_extracts=config.max_candidates,
        category_for=(feed_discovery.category_for_query
                      if planning_profile is None else None),
        trusted_date=(trusted_dating.fetch_publication_date
                      if trusted_date is None else trusted_date or None),
        trusted_url=trusted_dating.is_trusted_url,
        # Every eligible allowlisted candidate gets a dating attempt
        # (parallel, deadline-gated in the adapter): the cap covers
        # the whole raw pool, not just the pick cap.
        max_trusted_fetches=min(
            48, config.max_queries * config.max_per_query))
    retriever.now_ms = now
    # Discovery stage budget: bounded so search/extract/dating can
    # never starve the model stage (its own 60s budget starts after
    # collection). Past the deadline no new query/fetch/extract
    # starts; what already retrieved still validates and publishes.
    deadline = _time.monotonic() + max(5, min(discovery_seconds, 120))
    retriever.deadline = deadline
    # Seed semantics: entities named inside deadline/situation seeds
    # join external developments to the private fact, and (generic web
    # discovery only) seeds plan the queries. Publisher collection
    # passes a planning_profile of fixed channel topics and gets no
    # seed queries, so private terms never become fetch keys there.
    signals = tuple(signals) + tuple(
        feed_semantics.derived_entity_signals(signals))
    # Interest discovery is primary, seed-joins one flavour: seeds
    # keep a minority share of the query budget however urgent, and
    # top interests plan continuous discovery every edition whether
    # or not a seed record changed. Publisher collection
    # (planning_profile set) gets neither: channel keys only.
    if planning_profile is None and not interests:
        interests = interest_profile.extract_interests(
            signals, profile)
    seeds = (feed_semantics.seed_queries(
                 signals,
                 limit=max(1, (config.max_queries + 2) // 3))
             if planning_profile is None else [])
    mode, picked, rejected = feed_discovery.discovery_candidates(
        profile, brief, retriever, now_ms=now, config=config,
        past_posts=past_posts, signals=signals, broad_labels=broad_labels,
        planning_profile=planning_profile, seed_queries=seeds,
        # Interests assess candidates on both paths; only the
        # web path may turn them into queries (discovery_candidates
        # keeps publisher fetch keys fixed-channel only).
        interests=interests,
        deadline=deadline)
    result["queries"] = min(config.max_queries, len(dict.fromkeys(
        seeds + feed_discovery.plan_queries(
            planning_profile or profile, brief, config))))
    result["seed_queries"] = len(seeds)
    result["interest_queries"] = len(
        feed_discovery.plan_interest_queries(
            interests, interest_profile.place_label(interests, signals),
            limit=config.max_queries)) if planning_profile is None else 0
    result["trusted_dating"] = dict(
        getattr(retriever, "trusted_stats", {}))
    for _candidate, reason in rejected:
        result["rejected"][reason] = result["rejected"].get(reason, 0) + 1
    # Per-candidate reasons, bounded, so a silent empty edition is
    # diagnosable after the fact (publisher title/URL are public web
    # data; no owner material is recorded here).
    result["rejected_candidates"] = [
        dict(url=candidate.url, headline=candidate.headline[:160],
             publisher=candidate.publisher, reason=reason)
        for candidate, reason in rejected[:24]]
    # Hero backfill: an already-published article re-fetched with a
    # validated thumbnail is a near-duplicate by text, but ingesting
    # it again is exactly how its stored record gains the Image line
    # (content-hash revision; unchanged text ingests as unchanged).
    # Composition then supersedes the same post ID with the hero.
    rescued = [candidate for candidate, reason in rejected
               if reason == "near_duplicate"
               and getattr(candidate, "image_url", "")][:5]
    if rescued:
        result["backfill_candidates"] = len(rescued)
        picked = list(picked) + [c for c in rescued if c not in picked]
    if mode != "discovery" or not picked:
        return result
    records = []
    for candidate in picked:
        # Honest date label: a trusted page that carried only a
        # modified date is "Updated:", never dressed as published.
        label = "Updated" if getattr(candidate, "date_kind",
                                     "published") == "modified" \
            else "Published"
        provenance = "\n\nSource: %s — %s\n%s: %s" % (
            candidate.publisher, candidate.url, label,
            stamp(candidate.published_ms))
        provenance += discovery_adapter.publisher_date_provenance(candidate)
        # Thumbnail URL only (never image bytes), so article_items can
        # revalidate it against the channel allowlist at composition.
        # Counted in the provenance length below, so the summary budget
        # shrinks to fit instead of the record growing past its cap.
        if getattr(candidate, "image_url", ""):
            provenance += "\nImage: " + candidate.image_url
        headline = candidate.headline.strip()
        summary = candidate.summary.strip()
        budget = collector.MAX_TEXT - len(headline) - len(provenance) - 2
        if budget < 40:
            result["rejected"]["summary_out_of_bounds"] = \
                result["rejected"].get("summary_out_of_bounds", 0) + 1
            continue
        text = headline + "\n\n" + summary[:budget].rstrip() + provenance
        records.append(collector.LocalRecord(
            key=("web", candidate.source_id), category=candidate.category,
            text=text, sensitivity="ordinary",
            source_time=stamp(candidate.published_ms)))
    if not records:
        return result
    access = _access(store, scope, grant, lambda _key, _text: "ordinary", 30)
    observation = collector.LocalObservation(
        tuple(records), (), (), "ready", "web_discovery",
        len(records), len(records), 0)
    with store.host_operation(scope) as db:
        counts = gen.ingest_observation(
            db, store.current_scope(db), access, observation,
            safe_text=collector.safe_text)
    result.update(mode="discovery", candidates=len(records), counts=counts)
    return result



# --- conversation signals + personal context (Tasks 2.2-3.4 wiring) -------
#
# Production caller for the Phase 2/3 modules: leased conversation evidence
# (category "conversation", text prefixed "User: "/"Assistant: " by
# collector_primitives.collect_conversations) is turned into typed signals,
# authority-filtered personal contexts (assistant/publisher/feed text never
# creates a personal fact), reconciled per subject, tier-filtered to what
# may resurface, and related. Resolved/rejected subjects are suppressed:
# they leave the model request and any composed candidate naming them is
# dropped, so a settled topic cannot resurface as a fresh post. Only
# already-authorized leased local evidence is read; nothing is persisted.

_SUPPRESSED_STATES = frozenset(("rejected",))
_TOKEN = re.compile(r"[a-z0-9]+")


def _subject_tokens(text):
    return frozenset(_TOKEN.findall((text or "").casefold()))


def _overlaps(subject, text):
    """True when every token of ``subject`` appears in ``text``."""
    tokens = _subject_tokens(subject)
    return bool(tokens) and tokens <= _subject_tokens(text)


def personal_context_for_evidence(evidence, *, now_ms=None):
    """Derive (active contexts, relationships, suppressed subjects).

    ``evidence`` is the leased local evidence list. Contexts/relationships
    are plain dicts safe for the model request; suppressed subjects stay
    host-side (naming them to the model would reintroduce them).
    """
    now = (now_ms / 1000.0) if now_ms is not None else None
    contexts = []
    for record in evidence:
        if record.get("web") or record.get("category") != "conversation":
            continue
        text = record.get("text") or ""
        if text.startswith("User: "):
            author, body = "user", text[len("User: "):]
        elif text.startswith("Assistant: "):
            author, body = "assistant", text[len("Assistant: "):]
        else:
            continue    # unattributed: authority cannot be established
        refs = (personal_context.EvidenceRef(
            source=record.get("source_id", ""),
            key=(record.get("record_id", ""),),
            revision=record.get("revision", "")),)
        for signal in conversation_signals.extract_conversation_signals(
                body, author=author):
            if not signal.subject.strip():
                continue
            # derive_context applies authority + relevance: a non-personal
            # signal (e.g. an assistant suggestion) returns None and never
            # becomes a user preference.
            context = personal_context.derive_context(
                signal, evidence_refs=refs, now=now)
            if context is not None:
                contexts.append(context)
    reconciled = [item.context for item in
                  context_reconciliation.reconcile_contexts(contexts)]
    suppressed = tuple(sorted({
        context.subject for context in reconciled
        # A reconciled resolution keeps the closed kind (project etc.)
        # with state "resolved"; a decision is also state "resolved" but
        # is a settled choice that may surface, not a closed topic.
        if context.state in _SUPPRESSED_STATES
        or (context.state == "resolved" and context.kind != "decision")}))
    active = [context for context in
              context_tiers.resurfacing_contexts(reconciled, now=now)
              if not any(_overlaps(subject, context.subject)
                         or _overlaps(context.subject, subject)
                         for subject in suppressed)]
    relationships = personal_relationships.derive_relationships(active)
    return (
        [dict(kind=c.kind, subject=c.subject, state=c.state,
              intent=c.intent, desired_outcome=c.desired_outcome,
              tier=context_tiers.classify_context(c),
              confidence=c.confidence,
              evidence=[ref.key[0] for ref in c.evidence_refs if ref.key])
         for c in active],
        [dict(source=r.source, relation=r.relation, target=r.target)
         for r in relationships if not r.inferred],
        suppressed,
    )


def _is_suppressed(text, suppressed_subjects):
    return any(_overlaps(subject, text) for subject in suppressed_subjects)


# --- request / output -------------------------------------------------------

def _standing_instructions(user_instructions):
    """The owner's saved Feed instructions as a bounded prompt section.

    Owner intent steers topic and tone; it never overrides the recipe's
    evidence, safety or output rules, which are stated first and win on
    any conflict. Bounded to the client's 4000-character cap.
    """
    text = (user_instructions or "").strip()[:4000]
    if not text:
        return ""
    return ("\n\nThe person's standing Feed instructions, saved by them "
            "in the app, follow. Follow them for topic choice, emphasis "
            "and tone wherever they are compatible with the rules above; "
            "the rules above win on any conflict.\n" + text)


def build_request(plan, max_items=MAX_ITEMS, user_instructions="", repair=None,
                  published_history=()):
    """Canonical bytes for the local runtime: recipe + bounded evidence only.

    ``repair`` is the bounded guard-feedback for a retry attempt
    (rejected titles + reason codes, derived from the model's own
    previous output over this same leased evidence; it never leaves
    the host and adds no new evidence). ``user_instructions`` is the
    owner's standing Feed instructions (see _standing_instructions).
    ``published_history`` is the bounded live-post history (title +
    excerpt, host-side only): sent as exclusions on EVERY attempt so
    the model writes genuinely new joins or declines, instead of
    re-telling published material that composition then dedupes.
    """
    require(1 <= max_items <= MAX_ITEMS)
    recipe = feed_recipe if plan.surface == "feed" else ideas_recipe
    # Web (publisher) evidence never enters the model request: neither its
    # provenance URL/publisher/date nor its untrusted article text. Article
    # posts are composed deterministically from the leased record in
    # compose_feed, so the model cannot supply destinations, facts or the
    # action, and article text cannot steer local posts or spend the
    # 1800-token output budget.
    local = [e for e in plan.evidence if not e.get("web")]
    contexts, relationships, suppressed = personal_context_for_evidence(local)
    if suppressed:
        # Settled conversation topics leave the request entirely; other
        # families stay (compose_* still drops candidates naming them).
        local = [e for e in local if e["category"] != "conversation"
                 or not _is_suppressed(e["text"], suppressed)]
    if plan.surface == "feed":
        local.sort(key=lambda e: not e.get("timely_agenda", False))
    evidence = [dict(id=e["record_id"], revision=e["revision"], category=e["category"],
                     text=e["text"], source_time=e["source_time"],
                     **({key: e[key] for key in ("agenda_kind", "occurred_at", "due_at")
                         if e.get(key) is not None} if e.get("timely_agenda") else {})) for e in local]
    families = sorted({e["category"] for e in local})
    signals = specificity.extract_signals(local) \
        if plan.surface == "feed" else []
    # Structured seed+development pairing BEFORE the model call
    # (feed_semantics.join_pairs): the live zero-yield runs handed
    # the model one bundle per seed entry -- calendar/reminder/mail
    # as "primary" with the first unrelated context records as
    # "supporting" -- so summarising the entry was the easy path
    # and the anti-restatement guard rejected everything. Now each
    # seed is pre-matched to the record that adds information on
    # the same topic; the composer writes that join or declines
    # the pair, and an unpaired seed is never presented alone.
    # On a guard-repair retry the pairing rotates to each seed's
    # second-best development, so the retry prompt differs from
    # the greedy call that just restated.
    # Offer twice as many pairs as edition slots: the composer
    # declines pairs that add nothing (useful=false), and with
    # limit=max_items those declines starved the edition to the
    # single pair it accepted (live 2026-12-20: 4 pairs, 1 item,
    # twice). The adapter stops once max_items items exist.
    pairs = (feed_semantics.join_pairs(
        local, signals, limit=max_items * 2,
        alternate=bool(repair and repair.get("rotate_pairs")))
        if plan.surface == "feed" else [])
    if plan.surface == "feed":
        # Bundles mirror the pairs (development primary, seed as
        # supporting context) so even an adapter that only reads
        # bundles leads with what is new, never with the entry.
        # Standalone non-seed developments not used in a pair keep
        # their own bundle; seed records never anchor a bundle.
        by_id = {e["record_id"]: e for e in local}
        paired_devs = {pair["development"]["record_id"]
                       for pair in pairs}
        bundles = []
        for pair in pairs[:max_items]:
            dev = by_id[pair["development"]["record_id"]]
            seed = by_id[pair["seed"]["record_id"]]
            bundles.append(dict(
                primary=evidence_bundles._slot(dev),
                context=[evidence_bundles._slot(seed)],
                constraint=[], relationship=[], state=None,
                resolving=[], time_window=None,
                references=evidence_bundles.references([dev, seed])))
        for record in local:
            if len(bundles) >= max_items:
                break
            if record["category"] in feed_semantics.SEED_CATEGORIES \
                    or record["record_id"] in paired_devs:
                continue
            bundles.append(dict(
                primary=evidence_bundles._slot(record), context=[],
                constraint=[], relationship=[], state=None,
                resolving=[], time_window=None,
                references=evidence_bundles.references([record])))
        if not bundles:
            # One empty bundle: an adapter must decline (no items)
            # rather than fall back to summarising evidence records
            # one by one, which is restatement by construction.
            bundles = [dict(primary=None, context=[], constraint=[],
                            relationship=[], state=None, resolving=[],
                            time_window=None, references=[])]
    else:
        bundles = evidence_bundles.build_bundles(
            local, now_ms=None, max_supporting=3, max_bundles=max_items)
    # Seed roles: calendar/reminder/mail/message/health/home records
    # are starting points for synthesis and discovery, never material
    # to hand back as posts (feed_semantics). Named explicitly so the
    # composer cannot mistake a timely agenda seed for an assignment
    # to copy it into the edition.
    seeds = (feed_semantics.seeds_for_request(local, signals)
             if plan.surface == "feed" else [])
    instructions = recipe.INSTRUCTIONS + (
        _standing_instructions(user_instructions) if plan.surface == "feed" else "")
    body = dict(protocol="coco-local-inference-v1", recipe=plan.surface, instructions=instructions,
                evidence_families=families,
                output_schema=recipe.output_schema(max_items), max_items=max_items,
                # The installed host's native adapter (coco-foundation-model) hard-
                # rejects any value above 1800 (exit 69, runtime_failed). Kept at
                # the host limit even though the recipe allows richer output; raise
                # it only together with a runtime that accepts it.
                max_output_tokens=1800, evidence=evidence, bundles=bundles,
                seeds=seeds, join_pairs=pairs,
                **({"published_exclusions": [
                    dict(title=str(e.get("title") or "")[:160],
                         excerpt=str(e.get("body") or "")[:240])
                    for e in list(published_history)[:12]
                    if isinstance(e, dict) and e.get("title")]}
                   if plan.surface == "feed" and published_history else {}),
                **({"repair": repair} if repair else {}),
                personal_context=dict(contexts=contexts,
                                      relationships=relationships))
    raw = json.dumps(body, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
    # Exclusions yield first under the 64k request cap: evidence and
    # pairs are the material, history is steering.
    while len(raw) > 64 * 1024 and body.get("published_exclusions"):
        body["published_exclusions"] = body["published_exclusions"][:-1]
        if not body["published_exclusions"]:
            del body["published_exclusions"]
        raw = json.dumps(body, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
    require(len(raw) <= 64 * 1024, "unavailable")
    return raw


def _unique(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("duplicate key")
        out[key] = value
    return out


def _reject_constant(_value):
    raise ValueError("non-finite number")


def parse_output(raw):
    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique, parse_constant=_reject_constant)
    except (UnicodeError, ValueError, RecursionError):
        raise ValueError("malformed output envelope") from None
    if type(value) is not dict:
        raise ValueError("malformed output envelope")
    return value


def _semantic(*parts):
    norm = "\x00".join(" ".join(unicodedata.normalize("NFKC", p).casefold().split()) for p in parts)
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()[:40]


def _clean_text(value, limit):
    return (type(value) is str and value.strip() and len(value) <= limit
            and not (set(value) & _FORBIDDEN))


_BULLET = re.compile(r"^\s{0,3}[-*\u2022]\s+(.+)$", re.MULTILINE)


def _split_item(item):
    """One post per point. A body listing several top-level bullets becomes
    one (title, body) pair per bullet: the bullet is the title, the item's
    lead paragraph (if any) stays as the body's opening. A bullet-free body
    stays a single pair."""
    body = item["bodyMarkdown"] or ""
    bullets = [m.group(1).strip() for m in _BULLET.finditer(body)]
    if len(bullets) < 2:
        return [(item["title"], body)]
    lead = _BULLET.split(body, maxsplit=1)[0].strip()
    pairs = []
    for bullet in bullets:
        title = bullet[:FEED_LIMITS["title"]].rstrip()
        body_text = (lead + "\n\n" + bullet) if lead else bullet
        pairs.append((title, body_text[:FEED_LIMITS["body"]].rstrip()))
    return pairs


def _snake(category):
    snake = re.sub(r"(?<!^)(?=[A-Z])", "_", category).lower()
    snake = re.sub(r"[^a-z0-9]+", "_", snake).strip("_")[:64].rstrip("_")
    return snake if gen.CATEGORY.fullmatch(snake or "-") else "other"


def _refs(plan, sources):
    by_key = {(e["record_id"], e["revision"]): e for e in plan.evidence}
    refs = []
    for source in sources:
        e = by_key.get((source["id"], source["revision"]))
        if e is None:
            return None
        refs.append(dict(source_id=e["source_id"], record_id=e["record_id"], revision=e["revision"],
                         grant_id=e["grant_id"], grant_revision=e["grant_revision"]))
    return refs


_URGENCY = {"calendar": 0.9, "email": 0.75, "opportunity": 0.8,
            "briefing": 0.7, "goal": 0.55, "news": 0.6, "project": 0.5,
            "messaging": 0.65, "recommendation": 0.45, "agentFinding": 0.5,
            # Non-news discovery types: a live opportunity/notice/
            # release/event outranks a rediscovered note; a forecast is
            # short-lived and sits near news.
            "official_notice": 0.7, "release": 0.65, "event": 0.6,
            "programme": 0.65, "forecast": 0.55,
            "vault": 0.35, "other": 0.4}


# Category-specific freshness window (hours) — how long a
# development in this family stays current. A forecast is stale within
# hours; a rediscovered vault note is durable. Documented neutral values,
# not invented scores.
_FRESHNESS_WINDOW_HOURS = {
    "forecast": 12, "news": 24, "briefing": 24, "calendar": 48,
    "messaging": 72, "email": 72, "release": 24 * 7, "project": 24 * 7,
    "goal": 24 * 7, "recommendation": 24 * 7, "agentFinding": 24 * 7,
    "official_notice": 24 * 14, "event": 24 * 30, "opportunity": 24 * 30,
    "programme": 24 * 30, "vault": 24 * 30, "other": 24 * 7,
}

# Actionability by action kind: a reminder or plan is a real next step; a
# bare discussion is weaker. None = neutral 0.3, not an invented high score.
_ACTION_ACTIONABILITY = {
    "do_it": 0.95, "apply": 0.9, "remind": 0.9, "plan": 0.8, "draft": 0.8,
    "research": 0.75, "compare": 0.7, "review": 0.6, "discuss": 0.5,
}


def _action_actionability(item):
    action = item.get("action")
    if isinstance(action, dict):
        return _ACTION_ACTIONABILITY.get(action.get("kind"), 0.5)
    return 0.3


def _source_quality(item):
    """Per-candidate source reliability, never a single constant.

    The person's own words (vault) outrank a matched personal source, which
    outranks an unmatched external publisher claim. Unknown origin gets the
    documented neutral 0.6.
    """
    if item.get("category") == "vault":
        return 0.9
    if item.get("_matched"):
        return 0.8
    return 0.6


def _effort_mismatch(item):
    """Attention cost vs expected value (0 = good fit, 1 = poor fit)."""
    if item.get("_generic_publisher"):
        return 0.6
    if item.get("_deadline_proximity", 0.0) > 0.5 or \
            item.get("_personal_impact", 0.0) > 0.5:
        return 0.0
    return 0.2


_CUTOFF_KEYS = ("due", "due_at", "expires_at", "expiry", "closing",
                "closes_at", "closing_date", "start", "starts_at",
                "event_start", "offer_expires_at", "valid_until")


def _cutoff_ms(value):
    if type(value) is not str or not value:
        return None
    text = value if "T" in value else value + "T00:00:00.000Z"
    try:
        return timestamp_ms(text)
    except (Denied, ValueError):
        return None


def _expires_at(item, now):
    """Task 9.4: content-specific expiration, never None without cause.

    The earliest evidence-backed cutoff wins for any category -- a
    deadline's due date, an event's start, a vacancy's closing date, an
    offer's expiry -- gathered from matched-signal details and the item
    itself. Otherwise the category freshness window applies. Never
    invents an expiration date the evidence does not support.
    """
    category = item.get("category", "other")
    cutoffs = [_cutoff_ms(item.get(key)) for key in _CUTOFF_KEYS]
    for m in item.get("_matched", ()) or ():
        detail = getattr(m, "detail", {}) or {}
        cutoffs += [_cutoff_ms(detail.get(key)) for key in _CUTOFF_KEYS]
    hours = _FRESHNESS_WINDOW_HOURS.get(category, 24 * 7)
    return feed_algorithm.expiration_ms(cutoffs, now, hours)


def _scores(rank, count, category="other"):
    # Rank-derived relevance; urgency from the content family (a calendar
    # deadline outranks a rediscovered note). No invented per-item signal.
    relevance = round(1.0 - (rank / max(count, 1)) * 0.5, 3)
    return dict(relevance=relevance, urgency=_URGENCY.get(category, 0.4),
                usefulness=relevance)


def _rich_fields(item):
    """Validated optional editorial fields, copied verbatim to the post."""
    fields = {}
    emoji = item.get("emoji")
    if type(emoji) is str and 1 <= len(emoji) <= 8 and not (set(emoji) & _FORBIDDEN):
        fields["emoji"] = emoji
    if item.get("artwork") in feed_recipe.ARTWORK:
        fields["artwork"] = item["artwork"]
    if isinstance(item.get("action"), dict):
        fields["action"] = item["action"]
    if isinstance(item.get("blocks"), list) and item["blocks"]:
        fields["blocks"] = item["blocks"]
    return fields


def _live(db, kind, entity_id):
    row = db.execute("SELECT revision FROM publication_artifacts WHERE entity_kind=? AND id=?",
                     (kind, entity_id)).fetchone()
    return row[0] if row else None


def _claim_owner(db, claim):
    row = db.execute("SELECT entity_kind,id FROM publication_claims WHERE claim_key=?", (claim,)).fetchone()
    return tuple(row) if row else None


def _schema_valid(kind, entity):
    try:
        return pub._validator(kind).is_valid(entity)
    except Denied:
        return False


def _schema_error_paths(kind, entity):
    """First schema error paths (field names only, never values).

    schema_invalid as a bare count hid a contract pattern that
    rejected every article from the expanded publisher registry;
    the failing field path makes that class diagnosable from the
    receipt alone.
    """
    try:
        errors = sorted(pub._validator(kind).iter_errors(entity),
                        key=lambda e: list(e.absolute_path))
    except Denied:
        return ["validator_unavailable"]
    paths = []
    for error in errors[:3]:
        path = ".".join(str(part) for part in error.absolute_path)
        paths.append(path or error.validator)
    return paths


@dataclass(frozen=True)
class Composition:
    publication: dict | None
    accepted: int
    rejected: int
    strategies: tuple = ()
    # Counts-only guard funnel (funnel.py): rejections by reason,
    # accepted local/articles/backfills, candidates/ranked.
    stats: dict = None


def _rank_items(items, profile=None, past_posts=()):
    """Order composed items with the feed algorithm (value + MMR diversity).

    The taste profile is derived from the host feedback ledger (like =
    show more, discuss = strongest, dismiss/dislike = show less) plus
    owner signals extracted from leased evidence; with neither it is
    neutral and ordering comes from actionability, urgency, category
    freshness and diversity. Hard cuts (editorial rejection,
    near-duplicate, disliked topic) stay cut. Kind/topic-capped local
    items keep their place after the picked ones, so a kind cap cannot
    silently drop a valid post the edition still has room for — but
    generic-capped and publisher-capped articles stay cut: at most one
    generic publisher article and two per publisher per edition.
    """
    if not items:
        return []
    candidates = []
    for index, item in enumerate(items):
        candidates.append(feed_algorithm.Candidate(
            subject=item["semanticSubject"], update=item["semanticUpdate"],
            category=item["category"], topics=(item["semanticSubject"], item["title"]),
            publisher=item.get("publisher", ""),
            source_ids=tuple(src["id"] for src in item["sources"]),
            external=item["category"] in ("news", "opportunity"),
            age_hours=item.get("_age_hours", 0.0),
            freshness_window_hours=_FRESHNESS_WINDOW_HOURS.get(
                item["category"], 24 * 7),
            actionability=_action_actionability(item),
            urgency=max(_URGENCY.get(item["category"], 0.4),
                        item.get("_deadline_proximity", 0.0)),
            informative=0.7, source_quality=_source_quality(item),
            effort_mismatch=_effort_mismatch(item),
            specificity=item.get("_specificity", 0.0),
            entity_match=item.get("_entity_match", 0.0),
            local_relevance=item.get("_local_relevance", 0.0),
            deadline_proximity=item.get("_deadline_proximity", 0.0),
            personal_impact=item.get("_personal_impact", 0.0),
            generic_publisher=bool(item.get("_generic_publisher")),
            interest_match=item.get("_interest_match", 0.0),
            interest_label=item.get("_interest_label", ""),
            matched_labels=tuple(
                getattr(m, "label", str(m))
                for m in item.get("_matched", ())),
            matched_kinds=tuple(
                getattr(m, "kind", "entity")
                for m in item.get("_matched", ()))))
        candidates[-1].index = index
    picked, rejected = feed_algorithm.rerank(
        candidates, profile or feed_algorithm.TasteProfile(),
        edition_size=min(8, len(candidates)), past_posts=past_posts)
    capped = [c for c, reason in rejected
              if reason == "below_cut_or_capped"]
    return [items[c.index] for c in picked + capped
            if not feed_algorithm.editorial_reject(
                c, title=items[c.index].get("title", ""),
                body=items[c.index].get("bodyMarkdown", ""))
            and (not profile or profile.rejected_match(c.topics) < 0.5)]


def _hero_backfill(db, item):
    """Existing live post this article item would add a hero to, or None.

    Explicit supersede path for posts published before thumbnails (or
    before their feed carried one): the article was re-ingested with a
    validated Image line, article_items revalidated provenance and the
    channel CDN allowlist, and the semantic claim already belongs to a
    live post whose publisher block points at the same destination but
    has no imageURL. Anything else is an ordinary repeat and stays
    suppressed. Idempotent: once the payload carries the hero, this
    returns None and repeat suppression applies as before.
    """
    blocks = item.get("blocks") or []
    article = next((b for b in blocks
                    if b.get("kind") == "publisher_article"
                    and b.get("imageURL") and b.get("destination")), None)
    if article is None or len(_split_item(item)) != 1:
        return None
    key = "fs." + _semantic(item["semanticSubject"],
                            item["semanticUpdate"], "")
    owner = _claim_owner(db, "feed:semantic:" + key)
    if owner is None or owner[0] != "feed_post":
        return None
    revision = _live(db, "feed_post", owner[1])
    if revision is None:
        return None
    row = db.execute(
        """SELECT payload FROM publication_revisions
           WHERE entity_kind='feed_post' AND id=? AND revision=?""",
        (owner[1], revision)).fetchone()
    if row is None:
        return None
    try:
        payload = json.loads(row[0])
    except ValueError:
        return None
    if payload.get("semantic_key") != key:
        return None
    existing = [b for b in payload.get("blocks") or []
                if b.get("kind") == "publisher_article"]
    if any(b.get("imageURL") for b in existing):
        return None
    if not any(b.get("destination") == article["destination"]
               for b in existing):
        return None
    return owner[1], payload


def _candidate_resolved(db, scope, refs, now):
    """Plan 4.4 pre-publication resolution check for one candidate.

    ``refs`` are (record_id, revision, source_id, grant_id,
    grant_revision) snapshot tuples from candidate generation. The
    candidate is outdated when any cited record is no longer current
    at that revision -- withdrawn by an explicit completed/cancelled
    resolution, revised, or no longer synthesis-authorized -- or when
    a newer same-source record carries a resolution marker.
    """
    return any(not gen._record_current(db, scope, tuple(ref), now)
               or gen._record_resolved(db, scope, tuple(ref), now)
               for ref in refs)


def _deterministic_join_items(plan, signals, covered_seed_ids, *, now,
                              limit=3):
    """Editorial posts composed from strong pairs, no model needed.

    Bounded and provenance-exact: the development record supplies
    the substance (its opening sentences, verbatim-bounded), the
    matched seed signal supplies the join sentence and why, and
    both records are cited so withdrawal retracts the post. A
    pair qualifies only when the development is a non-seed record
    with real substance sharing a topic with the seed; cross-seed
    pairs stay model-only, because excerpting mail as a post
    would hand the owner their inbox back.
    """
    local = [e for e in plan.evidence if not e.get("web")]
    pairs = feed_semantics.join_pairs(local, signals, limit=6)
    items = []
    for pair in pairs:
        if len(items) >= limit:
            break
        seed, dev = pair["seed"], pair["development"]
        if seed["record_id"] in covered_seed_ids:
            continue
        if dev["category"] in feed_semantics.SEED_CATEGORIES:
            continue
        if dev["category"] in feed_semantics.RETROSPECTIVE_CATEGORIES:
            # Excerpting a diary/vault/memory record hands the owner
            # their own history back (live 2026-12-20: a diary note
            # published verbatim, frontmatter and all, duplicating
            # the model join about the same fact). Retrospective
            # records seed model joins; they are never excerpted.
            continue
        raw = dev["text"] or ""
        if raw.lstrip().startswith("---"):
            parts = raw.split("---", 2)
            if len(parts) == 3:
                raw = parts[2]
        text = " ".join(raw.replace("#", " ").split())
        if len(feed_semantics.distinctive_tokens(text)) < 10:
            continue
        sentences = re.split(r"(?<=[.!?])\s+", text)
        excerpt = ""
        for sentence in sentences:
            if excerpt and len(excerpt) + len(sentence) > 600:
                break
            excerpt = (excerpt + " " + sentence).strip()
            if len(excerpt) >= 240:
                break
        title = sentences[0].strip(" #*-") if sentences else ""
        if len(title) > 140:
            title = title[:140].rsplit(" ", 1)[0]
        if len(title.split()) < 3 or title.endswith("?"):
            continue
        matched = [sig for sig in signals
                   if sig.evidence and sig.evidence[0]
                   == seed["record_id"]]
        join = feed_semantics.join_sentence(matched)
        topic = (pair["shared_topics"][0].title()
                 if pair["shared_topics"] else "")
        if not join and topic:
            # Short agenda entries often yield no extracted signal;
            # the pair's shared entity is still the honest join
            # basis, named without quoting the seed entry itself.
            join = ("For you, this connects to the %s item in your "
                    "%s records, so it is worth checking against "
                    "that rather than treating it as general news."
                    % (topic, seed["category"]))
        if not join:
            continue
        assessed = specificity.assess(
            title + " " + excerpt, signals, now_ms=now)
        why = specificity.repair_why(
            "", assessed["matched"], now_ms=now, category="briefing")
        if specificity.classify_why(why) in (
                "generic", "sensitive", "unsupported"):
            if not topic:
                continue
            why = ("This names %s, which your records show you "
                   "track, rather than the broad topic alone." % topic)
        items.append(dict(
            semanticSubject=title,
            semanticUpdate=excerpt[:240],
            category="briefing", title=title,
            bodyMarkdown=excerpt + "\n\n" + join,
            why=why, _specificity=assessed["specificity"],
            _entity_match=assessed["entity_match"],
            _local_relevance=assessed["local_relevance"],
            _deadline_proximity=assessed["deadline_proximity"],
            _personal_impact=assessed["personal_impact"],
            _generic_publisher=False, _matched=assessed["matched"],
            sources=[dict(id=dev["record_id"],
                          revision=dev["revision"]),
                     dict(id=seed["record_id"],
                          revision=seed["revision"])],
            previews=[], blocks=[]))
    return items


def compose_feed(db, plan, payload, *, now, edition_kind, timezone, max_items=MAX_ITEMS,
                 stats=None, public_copy=None):
    evidence = {(e["record_id"], e["revision"]): feed_recipe.EvidencePolicy() for e in plan.evidence}
    # Guard funnel: filled progressively so a raising composition
    # (all items rejected) still leaves its counts with the caller.
    guard = stats if stats is not None else {}
    guard.update(rejected_by_reason={}, accepted_local=0, articles=0,
                 backfills=0, candidates=0, ranked=0)
    def _greject(reason, n=1):
        reasons = guard["rejected_by_reason"]
        reasons[reason] = reasons.get(reason, 0) + n
    # Strict Feed does not parse legacy model items at all.
    result = feed_recipe.validate_items({"items": []} if public_copy is not None else payload,
                                        evidence=evidence, max_items=max_items)
    rejected = result.rejected_count
    if rejected:
        _greject("validate_items_rejected", rejected)
    edition_owner = _claim_owner(db, "feed:slot:" + plan.slot_key)
    edition_id = edition_owner[1] if edition_owner else "ed." + new_id()
    previous_posts = []
    if edition_owner and _live(db, "feed_edition", edition_id):
        row = db.execute("""SELECT payload FROM publication_revisions WHERE entity_kind='feed_edition' AND id=?
            AND revision=?""", (edition_id, _live(db, "feed_edition", edition_id))).fetchone()
        previous_posts = [p for p in json.loads(row[0])["post_ids"] if _live(db, "feed_post", p)]
    posts, claimed, repeats, resolved = [], set(), 0, 0
    scope, _observed = pub._scope_row(db)
    # Owner signals from already-authorized leased local evidence only;
    # web records never create signals. They drive ranking, article
    # specificity/why, deterministic local candidates and why repair.
    _contexts, _relationships, suppressed = personal_context_for_evidence(
        [e for e in plan.evidence if not e.get('web')], now_ms=now)
    # Composition interest basis = discovery-stage basis. Discovery
    # plans from the full authorized pool (200 records, taste,
    # body-mined phrases); composition re-extracted signals from
    # the narrow leased slice alone, so interest/place/entity match
    # was 0 for every surviving article and all assessed generic
    # (4 scheduled runs, 2026-12-20). Derive the same basis here,
    # then keep only what this lease can cite: signals whose
    # evidence is leased (lease reservation puts top interests'
    # support records in the lease), and interests remapped to a
    # leased supporting record when their own evidence is unleased.
    leased_personal = {(e['record_id'], e['revision'])
                       for e in plan.evidence if not e.get('web')}
    leased_local = [e for e in plan.evidence if not e.get('web')]
    try:
        full_local = [e for e in gen._select_evidence(
            db, scope, now, surface='feed', max_records=200,
            max_bytes=256 * 1024) if not e.get('web')]
    except Exception:
        full_local = leased_local
    basis_signals, interests, taste = gen.interest_basis(
        db, scope, full_local, now)
    if not basis_signals:
        basis_signals = specificity.extract_signals(
            leased_local, now_ms=now)
        basis_signals = basis_signals + \
            feed_semantics.derived_entity_signals(basis_signals)
        interests = interest_profile.extract_interests(basis_signals)
        taste = fb.taste_profile(db, scope, now_ms=now)
    by_pair = {(e['record_id'], e['revision']): e for e in leased_local}
    for interest in interests:
        if interest.evidence and \
                tuple(interest.evidence[0]) in leased_personal:
            continue
        support = gen._support_record(interest, leased_local, by_pair)
        if support is not None:
            interest.evidence = (
                (support['record_id'], support['revision']),) + \
                tuple(tuple(pair) for pair in interest.evidence or ())
    signals = [sig for sig in basis_signals
               if tuple(getattr(sig, 'evidence', ()) or ())
               in leased_personal]
    # Interest signals join assessment directly (place interests
    # included: their signal view is kind interest, and the place
    # signal itself is in basis_signals when leased).
    known = {(sig.label.casefold(), sig.kind) for sig in signals}
    for interest in interests:
        if interest.evidence and \
                tuple(interest.evidence[0]) in leased_personal and \
                (interest.label.casefold(), 'interest') not in known:
            signals.append(interest.signal())
    guard.update(basis_interests=len(interests),
                 basis_signals=len(signals),
                 basis_citable=sum(
                     1 for i in interests if i.evidence and
                     tuple(i.evidence[0]) in leased_personal))
    profile = specificity.profile_from_signals(
        signals, taste or fb.taste_profile(db, scope, now_ms=now))
    from .publisher_feeds import article_items
    web_ids = {e['record_id'] for e in plan.evidence if e.get('web')}
    # The runtime cannot supply article destinations, facts, or the action.
    # Replace any model copy of a web item with the publisher's verified text.
    local = []
    evidence_by_id = {e['record_id']: e for e in plan.evidence}
    for item in result.items:
        if any(s['id'] in web_ids for s in item['sources']):
            _greject("web_evidence_composes_separately")
            continue
        # Anti-copy-paste guard: a model item that merely restates its
        # cited calendar/reminder/mail/message entry is not a post.
        # Counted as a repeat, not an output fault, so an edition with
        # nothing new is truthfully empty instead of failed or padded.
        cited = [evidence_by_id[s['id']] for s in item['sources']
                 if s['id'] in evidence_by_id]
        if (feed_semantics.is_restatement(
                item["title"], item["bodyMarkdown"], cited)
                or feed_semantics.is_internal_digest(
                    item["title"], item["bodyMarkdown"], cited)):
            _greject("restatement_of_seed")
            continue    # counted below via result.items - len(local)
        assessed = specificity.assess(
            item["title"] + " " + item["bodyMarkdown"] + " "
            + item["semanticSubject"], signals, now_ms=now)
        item = dict(item, _specificity=assessed["specificity"],
                    _entity_match=assessed["entity_match"],
                    _local_relevance=assessed["local_relevance"],
                    _deadline_proximity=assessed["deadline_proximity"],
                    _personal_impact=assessed["personal_impact"],
                    _generic_publisher=False,
                    _interest_match=assessed.get("interest_match", 0.0),
                    _interest_label=next(
                        (m.label for m in assessed["matched"]
                         if m.kind in ("interest", "preference")), ""),
                    _matched=assessed["matched"],
                    why=specificity.repair_why(
                        item["why"], assessed["matched"], now_ms=now,
                        category=item["category"]))
        local.append(item)
    strict = public_copy is not None
    articles = list(article_items(plan, now, signals=None if strict else signals,
                                  interests=[i for i in interests if i.phrases] if strict else interests,
                                  include_why_change=not strict, require_verified=strict))
    if public_copy is not None:
        # Only the indexed brief selected by the host for this exact revision
        # can supply copy. Destination, artwork, dating and citations stay host-owned.
        admitted = []
        matched = set()
        for item in articles:
            ref = item["sources"][0]
            key = ref["id"], ref["revision"]
            if key not in public_copy or key in matched or _published_destination(db, item):
                continue
            matched.add(key)
            title, body = public_copy[key]
            admitted.append(dict(item, title=title, bodyMarkdown=body))
        if len(public_copy) > len(admitted):
            _greject("public_source_no_longer_eligible", len(public_copy) - len(admitted))
            rejected += len(public_copy) - len(admitted)
        articles = admitted
    # Deterministic join composition fallback: when the model
    # restated (or declined) a strong seed+development pair, the
    # pair itself is still publishable editorial -- development
    # excerpt leading, join sentence stating the connection, both
    # records cited -- exactly the shape article_items uses for
    # external developments. It never publishes a seed alone, and
    # only for pairs the model did not already cover.
    covered_seeds = {src["id"] for item in local
                     for src in item["sources"]}
    deterministic = [] if public_copy is not None else _deterministic_join_items(
        plan, signals, covered_seeds, now=now)
    # Novelty/dedup BEFORE acceptance: a join re-telling published
    # material (near-duplicate title/subject/entities, not just an
    # exact semantic key) is a material_repeat here, not a ranked
    # candidate that silently dedupes to zero at publication. This
    # slot's own previous posts are exempt (recomposition).
    history = fb.published_history(db, exclude_ids=previous_posts)
    if history:
        novel_local = []
        for item in local:
            if feed_semantics.published_repeat(
                    item["title"], item["semanticSubject"],
                    item["semanticUpdate"], item["bodyMarkdown"],
                    history):
                _greject("material_repeat")
            else:
                novel_local.append(item)
        local = novel_local
        novel_det = []
        for item in deterministic:
            if feed_semantics.published_repeat(
                    item["title"], item["semanticSubject"],
                    item["semanticUpdate"], item["bodyMarkdown"],
                    history):
                _greject("material_repeat")
                repeats += 1
            else:
                novel_det.append(item)
        deterministic = novel_det
    # Deterministic local candidates (deadline approaching, awaiting
    # reply) are seeds, not posts: publishing them handed the owner
    # their own calendar/reminder entries back. They already drive
    # discovery queries, channel selection, ranking and why-text via
    # signals; composition publishes only external developments joined
    # to a seed and model synthesis that adds new information. When
    # neither exists the edition is smaller or empty, never filler.
    # Hero backfills bypass ranking/repeat suppression only: they are
    # the same post, same ID, gaining its validated hero. They do not
    # consume the generic/publisher caps (not new content), but they
    # do occupy edition slots, so they rank first to guarantee the
    # supersede lands instead of starving behind a full edition.
    backfills, fresh_articles = [], []
    for item in articles:
        found = None if public_copy is not None else _hero_backfill(db, item)
        if found is None:
            fresh_articles.append(item)
        else:
            backfills.append(dict(item, _backfill=found,
                                  _strategy="publisher"))
    guard.update(accepted_local=len(local), articles=len(articles),
                 backfills=len(backfills))
    candidates = [dict(item, _strategy=strategy)
                  for group, strategy in ((fresh_articles, "publisher"),
                                          (local, "local_model"),
                                          (deterministic, "local_rule"))
                  for item in group]
    strategies = []
    past = () if previous_posts else fb.past_post_texts(db)
    ranked = backfills + _rank_items(candidates, profile, past)
    guard.update(candidates=len(candidates) + len(backfills),
                 ranked=len(ranked))
    if len(candidates) - (len(ranked) - len(backfills)):
        _greject("ranked_out_or_editorial",
                 len(candidates) - (len(ranked) - len(backfills)))
    repeats += len(candidates) - (len(ranked) - len(backfills)) \
        + len(result.items) - len(local)
    # One fact, one post: the same fact arriving via calendar and
    # reminder (or model and publisher) in different words keeps only
    # its highest-ranked tell. Hero backfills are the same post, not a
    # second tell, and stay exempt.
    fresh, fact_repeats = feed_semantics.dedupe_items(
        [item for item in ranked if not item.get("_backfill")])
    if fact_repeats:
        _greject("same_fact_duplicate", fact_repeats)
        repeats += fact_repeats
        ranked = backfills + fresh
    generic_used, publisher_used = 0, {}
    agenda_ids = {e["record_id"] for e in plan.evidence if e.get("timely_agenda")}
    used_agenda = set()
    for _rank_pos, item in enumerate(ranked):
        if len(posts) >= max_items:
            _greject("edition_full_unexamined", len(ranked) - _rank_pos)
            break
        if suppressed and not item.get("_backfill") and _is_suppressed(
                " ".join(str(item.get(k, "")) for k in
                         ("semanticSubject", "title", "bodyMarkdown")),
                suppressed):
            rejected += 1    # resolved/rejected topic: do not resurface
            _greject("suppressed_topic")
            continue
        # Gate at composition, for every strategy (model,
        # deterministic local, publisher): a boilerplate, unsupported
        # or sensitive why is repaired from its matched signals or
        # the item is rejected -- never published as-is.
        if specificity.classify_why(item.get("why")) in (
                "generic", "sensitive", "unsupported"):
            repaired = specificity.validate_why(
                item.get("why"), item.get("_matched") or (),
                publisher=item.get("publisher", ""), now_ms=now)
            if not repaired:
                rejected += 1
                _greject("why_gate")
                continue
            item = dict(item, why=repaired)
        if item.get("_generic_publisher") and \
                feed_discovery.generic_stale(item.get("_age_hours", 0.0)):
            # Final filler ban, every strategy: generic material
            # older than the news window declines instead of
            # filling the edition.
            rejected += 1
            _greject("generic_stale_filler")
            continue
        refs = _refs(plan, item["sources"])
        if refs is None or item["previews"] or not _clean_text(item["why"], FEED_LIMITS["why"]):
            rejected += 1
            _greject("refs_preview_or_why_text")
            continue
        # A local rule and the model may describe the same single agenda
        # record in different words. Keep the highest ranked valid post.
        agenda_id = refs[0]["record_id"] if len(refs) == 1 and item["category"] == "calendar" else None
        if agenda_id not in agenda_ids:
            agenda_id = None
        # Final resolution check: a record resolved since the lease
        # (completed reminder, cancelled event, newer reply, changed
        # preference, withdrawn source) must not produce an outdated post.
        if _candidate_resolved(
                db, scope,
                [tuple(r[k] for k in ("record_id", "revision",
                                      "source_id", "grant_id",
                                      "grant_revision")) for r in refs],
                now):
            # Resolved since the lease is not a model-output fault (like
            # a repeat): it must not fail the whole edition as
            # output_rejected when every candidate resolved.
            resolved += 1
            _greject("resolved_since_lease")
            continue
        # Task 9.1-9.3 production gate: a candidate whose durable material
        # state (keyed by novelty/suppression identity, not headline) shows
        # no meaningful change against the last published state is a
        # re-tell, however it is worded. Backfills and this slot's own
        # previous posts are exempt (same post, not a resurfacing).
        material_key = feed_algorithm.suppression_key(
            item["semanticSubject"], item["category"],
            fb.associations_from_item(item))
        material = feed_algorithm.material_state(
            item["semanticSubject"], item["semanticUpdate"], item["category"])
        if not item.get("_backfill"):
            prior = gen.material_state_for(db, material_key)
            # A prior post from THIS edition is not a resurfacing:
            # same-fact duplicates were already removed by
            # dedupe_items, and two distinct items about one need
            # (a model join plus the external development it joins
            # to) must not suppress each other through the material
            # ledger written moments earlier in this same loop.
            if prior is not None and prior[1] not in previous_posts \
                    and prior[1] not in {p["id"] for p in posts}:
                changed, _why = feed_algorithm.meaningful_change(
                    prior[0], material)
                if not changed:
                    repeats += 1
                    _greject("material_repeat")
                    continue
        # One post per point: a body that lists several bullets becomes one
        # post per bullet, each titled by its own point, all sharing the
        # item's sources and explanation.
        splits = ([(item["title"], item["bodyMarkdown"])] if public_copy is not None
                  else _split_item(item))
        for index, (title, body) in enumerate(splits):
            if len(posts) >= max_items:
                break
            if public_copy is not None and _public_copy_repeat(title, body, history + posts):
                repeats += 1
                _greject("public_copy_repeat")
                continue
            if agenda_id is not None and agenda_id in used_agenda:
                repeats += 1
                _greject("agenda_repeat")
                break
            key = "fs." + _semantic(item["semanticSubject"], item["semanticUpdate"],
                                    title if len(splits) > 1 else "")
            owner = _claim_owner(db, "feed:semantic:" + key)
            if (key in claimed or not _clean_text(title, FEED_LIMITS["title"])
                    or not _clean_text(body, FEED_LIMITS["body"])):
                rejected += 1
                _greject("claimed_or_text_bounds")
                continue
            backfill = item.get("_backfill")
            if owner is not None and not backfill and (owner[0] != "feed_post" or owner[1] not in previous_posts):
                repeats += 1    # already delivered elsewhere: not new information, not a fault
                _greject("already_delivered_repeat")
                continue
            if backfill:
                # Same post, original text/date/scores; only the
                # hero block, evidence refs and revision change.
                # A backfilled post keeps its text, but not an
                # explanation that fails today's 7.3 gate; its refs
                # now include the personal dependency (plan 6.4), so
                # withdrawal retracts it and offline eligibility
                # accounts for the personal record.
                old_why = backfill[1].get("why")
                post = dict(backfill[1], id=backfill[0],
                            revision=new_id(), edition_id=edition_id,
                            why=old_why if specificity.classify_why(
                                old_why) not in (
                                    "generic", "sensitive",
                                    "unsupported") else item["why"],
                            sources=refs, blocks=item["blocks"],
                            offline_display_allowed=gen.run_offline_display(
                                db, plan,
                                [r["record_id"] for r in refs]))
                if not _schema_valid("feed_post", post):
                    rejected += 1
                    _greject("schema_invalid")
                    guard.setdefault("schema_invalid_paths", []).extend(
                        _schema_error_paths("feed_post", post))
                    continue
                claimed.add(key)
                posts.append(post)
                # Associations survive the revision.
                fb.record_associations(db, "feed_post", post["id"], item)
                continue
            post = dict(id=owner[1] if owner else "fp." + new_id(), revision=new_id(), edition_id=edition_id,
                        category=_snake(item["category"]), title=title, body=body,
                        why=item["why"], semantic_key=key, sources=refs, preview_ids=[],
                        created_at=stamp(now), expires_at=stamp(_expires_at(item, now)),
                        **_scores(len(posts), max_items, item["category"]),
                        **_rich_fields(item),
                        offline_display_allowed=gen.run_offline_display(db, plan, [r["record_id"] for r in refs]))
            if not _schema_valid("feed_post", post):
                rejected += 1
                _greject("schema_invalid")
                guard.setdefault("schema_invalid_paths", []).extend(
                    _schema_error_paths("feed_post", post))
                continue
            # Final edition caps, enforced at publication as well as in
            # ranking: one generic publisher article, two per publisher.
            publisher = item.get("publisher", "")
            if publisher and (publisher_used.get(publisher, 0)
                              >= feed_algorithm.MAX_PER_PUBLISHER
                              or (item.get("_generic_publisher")
                                  and generic_used
                                  >= feed_algorithm.MAX_GENERIC_PUBLISHER)):
                rejected += 1
                _greject("publisher_cap")
                continue
            claimed.add(key)
            posts.append(post)
            if agenda_id is not None:
                used_agenda.add(agenda_id)
            # Record the meaningful associations (need, strategy,
            # entities, publisher, action, anchor) for later taste learning,
            # so feedback is learned from more than the headline.
            fb.record_associations(db, "feed_post", post["id"], item)
            # Durable material state for the next novelty check (9.2).
            gen.record_material_state(db, material_key, material,
                                      post["id"], now)
            strategies.append((post["id"], post["revision"], item["_strategy"]))
            if publisher:
                publisher_used[publisher] = \
                    publisher_used.get(publisher, 0) + 1
                if item.get("_generic_publisher"):
                    generic_used += 1
    if not posts:
        if payload.get("items") and not repeats and not resolved:
            raise ValueError("all feed items rejected")
        return Composition(None, 0, rejected + repeats + resolved,
                           stats=guard)
    edition = dict(id=edition_id, revision=new_id(), slot_key=plan.slot_key, kind=edition_kind,
                   timezone=timezone, created_at=stamp(now), source_watermark=plan.source_watermark,
                   post_ids=[p["id"] for p in posts], **plan.generation)
    kept = {p["id"] for p in posts}
    # Edition replacement is authoritative for the slot being recomposed
    # (previous_posts not kept are tombstoned), and any live legacy
    # deterministic/restatement post is retired by the next published
    # edition even if the store purge has not run yet. Other editions'
    # posts stay: the stream is additive across slots by design.
    legacy = [row[0] for row in db.execute(
        """SELECT a.id,r.payload FROM publication_artifacts a
           JOIN publication_revisions r ON r.entity_kind=a.entity_kind
             AND r.id=a.id AND r.revision=a.revision
           WHERE a.entity_kind='feed_post' ORDER BY a.sequence""")
        if row[0] not in kept and pub.legacy_restatement(db, json.loads(row[1]))]
    supersedes = [dict(entity_kind="feed_post", id=p)
                  for p in dict.fromkeys(legacy + [p for p in previous_posts
                                                   if p not in kept])]
    publication = dict(surface="feed", idempotency_key=plan.idempotency_key, generation=plan.generation,
                       edition=edition, posts=posts, supersedes=supersedes[:pub.MAX_SUPERSEDES])
    return Composition(publication, len(posts), rejected + resolved,
                       tuple(strategies), stats=guard)


_IDEA_FIELDS = ("semanticSubject", "semanticAction", "semanticDeliverable", "title", "summary", "detail",
                "suitability", "outcome")


def compose_ideas(db, plan, payload, *, now, max_items=MAX_ITEMS):
    if not Draft202012Validator(ideas_recipe.output_schema(max_items)).is_valid(payload):
        raise ValueError("malformed ideas envelope")
    proposals, claimed, rejected = [], set(), 0
    _contexts, _relationships, suppressed = personal_context_for_evidence(
        [e for e in plan.evidence if not e.get('web')], now_ms=now)
    for item in payload["proposals"]:
        refs = _refs(plan, item["sources"])
        texts = [item[k] for k in _IDEA_FIELDS] + [d[k] for d in item["deliverables"] for k in d] \
            + list(item["missingInformation"])
        key = "is." + _semantic(item["semanticSubject"], item["semanticAction"], item["semanticDeliverable"])
        owner = _claim_owner(db, "ideas:semantic:" + key)
        if (_is_suppressed(" ".join(texts), suppressed)
                or refs is None or key in claimed or len({r["record_id"] for r in refs}) != len(refs)
                or any(set(t) & _FORBIDDEN for t in texts)
                or any(feed_recipe._ACTIVE.search(t) or feed_recipe._CREDENTIAL.search(t) for t in texts)
                or (owner is not None and owner[0] != "idea_proposal")):
            rejected += 1
            continue
        if item["requiredCapabilities"] or item["requiredConnections"]:
            # No capability/connection ledger exists: cannot claim readiness.
            readiness, reason = "blocked", "capability_registry_unavailable"
        elif item["missingInformation"]:
            readiness, reason = "needs_info", "missing_information"
        else:
            readiness, reason = "ready", "requirements_met"
        proposal = dict(id=owner[1] if owner else "ip." + new_id(), revision=new_id(),
                        category=_snake(item["category"]), title=item["title"], summary=item["summary"],
                        detail=item["detail"], suitability=item["suitability"], outcome=item["outcome"],
                        semantic_key=key, sources=refs, preview_ids=[],
                        deliverables=[dict(title=d["title"], description=d["description"])
                                      for d in item["deliverables"]],
                        requirements=[], missing_information=list(item["missingInformation"]),
                        readiness=readiness, readiness_reason=reason, created_at=stamp(now), expires_at=None,
                        **_scores(len(proposals), len(payload["proposals"])),
                        execution_offer=dict(mode="user_authored"),
                        offline_display_allowed=gen.run_offline_display(db, plan, [r["record_id"] for r in refs]),
                        **plan.generation)
        if not _schema_valid("idea_proposal", proposal):
            rejected += 1
            continue
        claimed.add(key)
        proposals.append(proposal)
    if not proposals:
        if payload["proposals"]:
            raise ValueError("all ideas rejected")
        return Composition(None, 0, rejected)
    kept = {p["id"] for p in proposals}
    stale = [r[0] for r in db.execute("""SELECT id FROM publication_artifacts WHERE entity_kind='idea_proposal'
        ORDER BY sequence""") if r[0] not in kept]
    publication = dict(surface="ideas", idempotency_key=plan.idempotency_key, generation=plan.generation,
                       proposals=proposals,
                       supersedes=[dict(entity_kind="idea_proposal", id=i) for i in stale[:pub.MAX_SUPERSEDES]])
    return Composition(publication, len(proposals), rejected)


LIVE_IDEAS = 12             # a short list worth reading, not an archive
IDEA_LIFE_MS = 21 * 86400000
_IDEA_CATEGORY = {"calendar": "calendar", "document": "documents", "research": "web_research",
                  "creative": "creative", "project": "projects", "learning": "learning",
                  "everyday": "everyday"}
_FAMILY_WORDS = {"sent": "email", "received": "email", "messages": "messages", "notes": "notes",
                 "calendar": "calendar", "reminders": "reminders", "document": "files"}
_TOOL_WORDS = {"mail": "email", "calendar": "calendar", "reminders": "reminders", "notes": "notes",
               "messages": "messages", "document": "files", "home": "smart home"}


def _and(words):
    words = list(dict.fromkeys(words))
    return words[0] if len(words) == 1 else ", ".join(words[:-1]) + " and " + words[-1]


def _idea_history(db):
    """(live ideas, titles offered, those safe to send, answers per subject, refused ids).

    Only titles written here from public subjects may go back to the writer:
    older ideas were worded from the owner's own records.
    """
    live = [(row[0], json.loads(row[1])) for row in db.execute(
        """SELECT a.id,r.payload FROM publication_artifacts a JOIN publication_revisions r
           ON r.entity_kind=a.entity_kind AND r.id=a.id AND r.revision=a.revision
           WHERE a.entity_kind='idea_proposal' ORDER BY a.sequence DESC""")]
    fb.ensure(db)
    judged = db.execute("""SELECT s.artifact_id,s.topic_label,s.dismissed OR s.reaction='dislike',
        s.interest='accepted' OR s.reaction IN ('like','love'),a.subject FROM feedback_state s
        LEFT JOIN feedback_associations a ON a.artifact_kind=s.artifact_kind AND a.artifact_id=s.artifact_id
        WHERE s.artifact_kind='idea_proposal' ORDER BY s.updated_ms DESC LIMIT 60""").fetchall()
    offered = list(dict.fromkeys([idea["title"] for _id, idea in live] + [row[1] for row in judged]))
    authored = {row[0] for row in db.execute("""SELECT artifact_id FROM feedback_associations
        WHERE artifact_kind='idea_proposal' AND strategy='authored'""")}
    public = list(dict.fromkeys([idea["title"] for i, idea in live if i in authored]
                                + [row[1] for row in judged if row[0] in authored]))
    balance = Counter()
    for _id, _title, no, yes, subject in judged:
        balance[subject] += bool(yes) - bool(no)
    return live, offered, public, balance, {row[0] for row in judged if row[2]}


def _idea_subjects(db, plan, learned, balance, now, limit=8):
    """Subjects for this set: a weighted draw, so strong ones lead and all get a turn."""
    from personalization.interest_topics import TOPICS
    rows = {}
    for record in plan.evidence:
        topic, weight, families = learned.get(record["record_id"], (None, 0, ()))
        if topic in TOPICS and balance[topic] > -2:     # two refusals rest a subject
            weight *= 1.25 ** max(-1, min(3, balance[topic]))
            rows[topic] = (record, interest_profile.Interest(topic, weight), families)
    turns = interest_profile.take_turns([row[1] for row in rows.values()], now)[:limit]
    return [(turn.label, rows[turn.label][0],
             "%s keeps coming up in your %s." % (
                 (turn.label[:1].upper() + turn.label[1:]).replace(" tv", " TV"),
                 _and(_FAMILY_WORDS[f] for f in rows[turn.label][2] if f in _FAMILY_WORDS)),
             TOPICS[turn.label][:6]) for turn in turns]


def compose_authored_ideas(db, plan, items, subjects, tools, *, now, language, rejected):
    """Judge authored ideas and build one publication; counts reasons in ``rejected``."""
    live, offered, _public, _balance, refused = _idea_history(db)
    history = [dict(title=title) for title in offered]
    used, proposals, notes = set(), [], []
    for item in items:
        problem = ideas_recipe.authored_problem(item, subjects=len(subjects), tools=tools)
        lead = subjects[item["subjects"][0]] if problem is None else None
        if problem is None and lead[0] in used:
            problem = "repeated_subject"
        if problem is None and (ideas_recipe.reworded(item["title"], [h["title"] for h in history])
                                or feed_semantics.published_repeat(
                                    item["title"], None, None, item["summary"], history)):
            problem = "already_offered"
        key = "is." + _semantic("authored", item["title"]) if problem is None else ""
        if problem is None and _claim_owner(db, "ideas:semantic:" + key) is not None:
            problem = "already_offered"
        if problem is not None:
            rejected[problem] += 1
            continue
        cited = [subjects[n][1] for n in item["subjects"]]
        proposal = dict(
            id="ip." + new_id(), revision=new_id(), category=_IDEA_CATEGORY[item["kind"]],
            title=item["title"].strip(), summary=item["summary"].strip(), detail=item["detail"].strip(),
            # Our own sentence where we can write it; the model only translates it.
            suitability=lead[2] if language.split("-")[0].lower() == "en" else item["why"].strip(),
            outcome=item["summary"].strip(), semantic_key=key,
            sources=[{k: r[k] for k in ("source_id", "record_id", "revision", "grant_id", "grant_revision")}
                     for r in cited],
            preview_ids=[], deliverables=[dict(title=p["title"].strip(), description=p["description"].strip())
                                          for p in item["parts"]],
            requirements=[], missing_information=[], readiness="ready", readiness_reason="requirements_met",
            created_at=stamp(now), expires_at=stamp(now + IDEA_LIFE_MS), **_scores(len(proposals), len(items)),
            execution_offer=dict(mode="user_authored"),
            offline_display_allowed=gen.run_offline_display(db, plan, [r["record_id"] for r in cited]),
            **plan.generation)
        if not _schema_valid("idea_proposal", proposal):
            rejected["malformed"] += 1
            continue
        used.add(lead[0])
        history.append(dict(title=proposal["title"], body=proposal["summary"]))
        proposals.append(proposal)
        notes.append((proposal["id"], lead[0]))
    if not proposals:
        return Composition(None, 0, sum(rejected.values()))
    # Good ideas stay until aged out or crowded out by newer ones. A refused one
    # stays stored until it expires (the phone hides it): replacing it would erase
    # the refusal too, and the next set could offer the same thing again.
    learned_ids = {r["record_id"] for r in plan.evidence}
    kept = [i for i, idea in live
            if all(ref["record_id"] in learned_ids for ref in idea["sources"])
            and (idea["expires_at"] is None or timestamp_ms(idea["expires_at"]) > now)]
    kept = refused.intersection(kept).union([i for i in kept if i not in refused][:LIVE_IDEAS - len(proposals)])
    gone = [i for i, _idea in live if i not in kept]
    for idea_id, subject in notes:
        fb.record_associations(db, "idea_proposal", idea_id, dict(semanticSubject=subject, _strategy="authored"))
    return Composition(dict(surface="ideas", idempotency_key=plan.idempotency_key, generation=plan.generation,
                            proposals=proposals, supersedes=[dict(entity_kind="idea_proposal", id=i)
                                                             for i in gone[:pub.MAX_SUPERSEDES]]),
                       len(proposals), sum(rejected.values()))


# --- orchestration ----------------------------------------------------------

def _exclusion_titles(published_history):
    titles = []
    for entry in published_history or ():
        title = (entry.get("title") if isinstance(entry, dict)
                 else str(entry or "")).strip()
        if title and title not in titles:
            titles.append(title[:160])
    return titles[:16]


def _prune_repeat_items(items, published_history):
    """Drop items re-telling published history or an earlier kept item.

    Keeps a repeat from occupying an edition slot in the merged
    payload while repair attempts run (the five-runs-to-zero shape:
    one post, then every later join deduped against it).
    """
    kept = []
    for item in items or ():
        if type(item) is not dict:
            continue
        history = list(published_history or ()) + kept
        if feed_semantics.published_repeat(
                item.get("title"), item.get("semanticSubject"),
                item.get("semanticUpdate"), item.get("bodyMarkdown"),
                history):
            continue
        kept.append(item)
    return kept


def _guard_feedback(plan, payload, max_items, stats=None,
                    allow_fill=True, published_history=(), attempt=0):
    """(accepted_local, repair_feedback_or_None) for a model payload.

    Mirrors compose_feed's anti-restatement guard without composing:
    an item citing web evidence is dropped there (articles compose
    deterministically), an item merely restating its cited seed is
    guard-rejected. When nothing local survives but the model did
    produce items (or produced none while seeds exist), the retry
    request carries the rejection reasons back to the same local
    model -- bounded titles/reason codes from its own output -- so
    it can rewrite each as a join (seed + the record that adds new
    information, join stated in the body) or drop it, instead of
    the edition silently publishing zero. Feedback is None when at
    least one local item already survives: partial yield publishes
    as-is rather than spending another model call.
    """
    exclusions = _exclusion_titles(published_history)
    if stats is not None:
        stats.update(rejected_by_reason={}, accepted=0)
    def _rej(reason):
        if stats is not None:
            reasons = stats["rejected_by_reason"]
            reasons[reason] = reasons.get(reason, 0) + 1
    evidence = {(e["record_id"], e["revision"]):
                feed_recipe.EvidencePolicy() for e in plan.evidence}
    try:
        result = feed_recipe.validate_items(
            payload, evidence=evidence, max_items=max_items)
    except ValueError:
        _rej("validate_items_envelope")
        # Envelope failure / every item invalid used to return no
        # repair, so one malformed model item killed the edition
        # outright (live 2026-12-20 run 3: 1 item, envelope reject,
        # zero published, no retry). Rotate pairs and ask again
        # with the shape spelled out; composition still decides
        # the final payload.
        return 0, dict(
            attempt_reason="invalid_output_envelope",
            rejected=[dict(
                title="",
                reason="invalid_output_envelope",
                directive="Your previous output did not validate: "
                          "return at most the requested number of "
                          "items, each with semanticSubject, "
                          "semanticUpdate, category, title, "
                          "bodyMarkdown, why, sources citing the "
                          "pair records exactly, and previews.")],
            rotate_pairs=True, rejected_seed_ids=[],
            published_exclusions=exclusions, attempt=attempt,
            instruction="Produce only valid join items as directed, "
                        "or fewer/no items. Never reword a seed "
                        "entry.")
    if result.rejected_count:
        for _ in range(result.rejected_count):
            _rej("validate_items_rejected")
    web_ids = {e["record_id"] for e in plan.evidence if e.get("web")}
    by_id = {e["record_id"]: e for e in plan.evidence}
    accepted, rejected = 0, []
    accepted_items = []
    accepted_titles = []
    rejected_seed_ids = []
    for item in result.items:
        if any(src["id"] in web_ids for src in item["sources"]):
            _rej("web_evidence_composes_separately")
            rejected.append(dict(
                title=item["title"][:160],
                reason="web_evidence_composes_separately",
                directive="Do not cite web/publisher records; they "
                          "publish separately. Rewrite from local "
                          "records only, or drop this item."))
            continue
        cited = [by_id[src["id"]] for src in item["sources"]
                 if src["id"] in by_id]
        if (feed_semantics.is_restatement(
                item["title"], item["bodyMarkdown"], cited)
                or feed_semantics.is_internal_digest(
                    item["title"], item["bodyMarkdown"], cited)):
            _rej("restatement_of_seed")
            rejected_seed_ids.extend(
                record["record_id"] for record in cited
                if record.get("category")
                in feed_semantics.SEED_CATEGORIES)
            rejected.append(dict(
                title=item["title"][:160],
                reason="restatement_of_seed",
                directive="This only hands a calendar/reminder/mail/"
                          "diary/vault/"
                          "message entry back. Rewrite it as a join: "
                          "cite the seed AND another record that adds "
                          "new information (a development, comparison, "
                          "implication or local opportunity), state "
                          "that join in the body, and lead with what "
                          "is new. If no cited record adds anything, "
                          "drop the item instead of rewording it."))
        elif (matched := feed_semantics.published_repeat(
                item["title"], item["semanticSubject"],
                item["semanticUpdate"], item["bodyMarkdown"],
                list(published_history or ()) + accepted_items)):
            # Pre-acceptance novelty: near-duplicate of published (or
            # already-accepted this run) material. Naming the matched
            # post lets repair write a different join or decline,
            # instead of composition deduping it after acceptance.
            _rej("material_repeat")
            rejected_seed_ids.extend(
                record["record_id"] for record in cited
                if record.get("category")
                in feed_semantics.SEED_CATEGORIES)
            rejected.append(dict(
                title=item["title"][:160],
                reason="material_repeat",
                directive="This re-tells already-published material "
                          "(\"%s\") in new words. Do not reword it. "
                          "Write a genuinely different join -- a "
                          "different development, comparison or "
                          "opportunity -- or drop the item and return "
                          "fewer/no items." % matched[:160]))
        else:
            accepted += 1
            accepted_items.append(item)
            accepted_titles.append(item["title"][:160])
    if stats is not None:
        stats["accepted"] = accepted
    if accepted >= max_items or not allow_fill:
        return accepted, None
    if accepted:
        # Fill repair: one accepted join used to end the model
        # stage, so editions published a single post while other
        # pairs went untried (live 2026-12-20: 1 item, then the
        # same fact material-repeated next run). Rotate to
        # alternate developments and ask for additional, different
        # joins; the caller merges payloads across attempts and
        # composition dedupes. Bounded by the attempt cap.
        return accepted, dict(
            attempt_reason="fill_edition",
            rejected=rejected[:8],
            rotate_pairs=True,
            rejected_seed_ids=sorted(set(rejected_seed_ids))[:8],
            published_exclusions=exclusions, attempt=attempt,
            instruction="Repair attempt %d. You produced %d acceptable item(s) but the "
                        "edition holds %d. Produce additional, "
                        "different join items from the rotated "
                        "pairs -- do not repeat these titles: %s. "
                        "Each item: seed plus a development that "
                        "adds new information, join stated in the "
                        "body, both records cited. Fewer/no items "
                        "is fine if nothing else genuinely joins."
                        % (attempt + 1, accepted, max_items,
                           "; ".join(accepted_titles) or "none")
                        + (" Already published -- never re-tell these, "
                           "even reworded: %s." % "; ".join(exclusions)
                           if exclusions else ""))
    if rejected:
        return 0, dict(
            attempt_reason="guard_rejected_all_items",
            rejected=rejected[:8],
            # The retry must not be the identical greedy call:
            # pairing rotates to alternate developments and the
            # adapter puts this feedback in the prompt itself.
            rotate_pairs=True,
            rejected_seed_ids=sorted(set(rejected_seed_ids))[:8],
            published_exclusions=exclusions, attempt=attempt,
            instruction="Repair attempt %d: your previous items were "
                        "all rejected (restatement and/or re-telling "
                        "published material). This attempt is not a "
                        "repeat of the last: pairs are rotated and "
                        "the rejected titles are excluded. Produce "
                        "only genuinely different join items as "
                        "directed per item, or fewer/no items -- "
                        "declining cleanly beats a reworded repeat. "
                        "Never reword a seed entry or a published "
                        "post." % (attempt + 1)
                        + (" Already published -- never re-tell these, "
                           "even reworded: %s." % "; ".join(exclusions)
                           if exclusions else ""))
    if not result.items and any(
            e.get("category") in feed_semantics.SEED_CATEGORIES
            for e in plan.evidence if not e.get("web")):
        return 0, dict(
            attempt_reason="empty_output_with_seeds",
            rejected=[], rotate_pairs=True, rejected_seed_ids=[],
            published_exclusions=exclusions, attempt=attempt,
            instruction="You returned no items, but seed records "
                        "exist. Look again for a join: a seed plus "
                        "another record that adds a development, "
                        "comparison, implication or local opportunity, "
                        "with the join stated in the body and both "
                        "records cited. Return no items only if the "
                        "evidence genuinely supports nothing new."
                        + (" Already published -- never re-tell these, "
                           "even reworded: %s." % "; ".join(exclusions)
                           if exclusions else ""))
    return 0, None


def _record(store, scope, plan, state, reason, *, retryable=False, digest=None):
    try:
        with store.host_operation(scope) as db:
            return gen.finish(db, store.current_scope(db), plan, state, reason,
                              retryable=retryable, output_digest=digest)
    except Denied:
        return False   # epoch rotated: invalidate already cancelled the job


def _collect_publisher(store, publisher, *, require_verified=False):
    """Bounded publisher-feed collection before the lease, counts only.

    ``publisher`` is the host admin's opt-in wiring: dict(grant=..., topics=
    (...)) with an optional ``load`` fetcher (tests); the grant must already
    exist (discover+read+index+synthesize, adapter 'web-discovery',
    provider 'publisher-feeds', web root bound) — nothing here creates a
    grant, widens topics, or sends private terms anywhere: topics are the
    fixed CHANNELS keys and retrieval is the fixed endpoints only. Any
    failure (revoked/stale grant, unavailable feed, bad wiring) degrades to
    local-only generation for this slot instead of failing the edition;
    revocation itself retracts already-published articles through the
    store's invalidate hook, not through this path.
    """
    try:
        require(type(publisher) is dict and set(publisher) <= {"grant", "topics", "load"})
        from . import publisher_feeds
        # topics omitted = signal-driven auto-selection from the
        # registry; topics present = the owner's explicit subscription.
        outcome = publisher_feeds.collect(
            store, publisher["grant"], publisher.get("topics"),
            load=publisher.get("load") or publisher_feeds.fetch,
            require_verified=require_verified)
    except Exception:
        return dict(mode="unavailable", candidates=0, unavailable_sources=0)
    # Never strip stage counts here: queries/dating stripped at this
    # whitelist is exactly how zero-yield stayed silent (the funnel
    # receipt is built from this summary).
    return dict(mode=outcome["mode"], candidates=outcome["candidates"],
                queries=outcome.get("queries", 0),
                seed_queries=outcome.get("seed_queries", 0),
                unavailable_sources=outcome.get("unavailable_sources", 0),
                rejected=outcome.get("rejected", {}),
                rejected_candidates=outcome.get(
                    "rejected_candidates", []),
                trusted_dating=outcome.get("trusted_dating", {}),
                counts=outcome.get("counts"),
                backfill_candidates=outcome.get(
                    "backfill_candidates", 0))


def run_surface(store, surface, slot_key, *, program_paths, verify_isolation, edition_kind="manual",
                timezone="UTC", max_items=MAX_ITEMS, seconds=60, sandbox=True, publisher=None,
                recollect=None, collectors=None, web=None, user_instructions=None, writer=None):
    """One complete authorized generation attempt for a surface slot.

    Returns a dict with fixed fields: outcome (published | replayed | empty |
    failed | unavailable | busy), reason, job_id, run_id, receipt, accepted,
    rejected, publisher (counts-only collection summary, or None when no
    publisher wiring was supplied), funnel (per-stage yield receipt,
    funnel.py -- present on EVERY exit, never stripped), empty_reason
    (loud zero-yield diagnosis or None), partial (published despite a
    model/deadline/compose failure). Never returns model text or evidence.

    ``recollect`` / ``collectors`` (feed surface only) wire re-collection
    of already-granted memory/document sources and grant-gated MCP
    families before the lease, in that order, before publisher
    collection. ``publisher`` (feed surface only) wires the opt-in publisher-feed
    collector into the run: collection happens after the slot is claimed
    and before the lease snapshots evidence, so a replayed slot never
    refetches and fresh articles join this edition. The installed host
    admin supplies it; without it the run is local-only exactly as before.
    ``web`` (feed only) is a callable(store) -> counts dict wiring
    generic web discovery as a pre-lease stage AFTER recollection/
    collectors, so seed queries derive from this edition's fresh
    evidence, not the previous edition's. ``seconds`` is the total
    model budget for the slot, split across the first attempt and
    bounded guard-repair retries; a model failure/deadline no longer
    fails the whole edition when deterministic article posts exist
    (partial results publish, fixture runtime only).

    ``writer`` authors the copy instead of the local runtime:
    callable(request bytes, seconds=) -> (envelope bytes, route). For Feed it is
    given published article text only; for Ideas, subject and tool names only.

    Production Feed reads the approved device language from the scope store.
    It uses one public-only writer call and cannot fall back to legacy producers.
    Production Ideas offers work around learned subjects (see _run_ideas).
    """
    result = _run_surface_impl(store, surface, slot_key, program_paths=program_paths,
                               verify_isolation=verify_isolation, edition_kind=edition_kind,
                               timezone=timezone, max_items=max_items, seconds=seconds,
                               sandbox=sandbox, publisher=publisher,
                               recollect=recollect, collectors=collectors,
                               web=web, user_instructions=user_instructions, writer=writer)
    _publish_surface_status(store, surface)
    return result


def _publish_surface_status(store, surface):
    """Publish the ledger-derived generation_status for the surface so paired
    devices stop showing the waiting state. Never fails the caller."""
    try:
        scope = store.worker_scope()
        with store.host_operation(scope) as db:
            current = store.current_scope(db)
            pub.publish_status(db, current, gen.generation_status(db, current, surface))
    except Exception:
        # A status problem must not mask the run outcome; the next run retries.
        return False
    return True


def _funnel_finish(result, funnel, outcome, reason, **fields):
    """Attach the funnel receipt to every run_surface exit.

    No exit path may return without it: a stripped receipt is how
    zero-yield stayed silent. ``empty_reason`` is mirrored top-level
    so the scheduled log line is greppable for the loud diagnosis.
    """
    result.update(fields)
    result["outcome"] = outcome
    result["reason"] = reason
    snapshot = funnel.snapshot(outcome, reason)
    result["funnel"] = snapshot
    result["empty_reason"] = snapshot["empty_reason"]
    result["partial"] = snapshot["partial"]
    return result


def _compose_and_publish(store, scope, plan, payload, *, surface,
                         edition_kind, timezone, max_items, digest,
                         guard_stats, public_copy=None, expected_language=None):
    """Compose + publish in one host_operation; (composition, receipt)."""
    with store.host_operation(scope) as db:
        current = store.current_scope(db)
        if expected_language is not None and feed_instructions.generation_language(db) != expected_language:
            raise Denied("conflict")
        _scope, now = pub._scope_row(db)
        if surface == "feed":
            composition = compose_feed(
                db, plan, payload, now=now, edition_kind=edition_kind,
                timezone=timezone, max_items=max_items,
                stats=guard_stats, public_copy=public_copy)
        else:
            composition = compose_ideas(db, plan, payload, now=now,
                                        max_items=max_items)
        if composition.publication is None:
            return composition, None
        receipt = pub.publish(db, current, composition.publication,
                              **gen.ports(plan, digest))
        if composition.strategies:
            db.execute("""CREATE TABLE IF NOT EXISTS feed_post_strategy(
                entity_kind TEXT NOT NULL CHECK(entity_kind='feed_post'),
                id TEXT NOT NULL, revision TEXT NOT NULL,
                strategy TEXT NOT NULL CHECK(strategy IN ('publisher','local_rule','local_model')),
                PRIMARY KEY(entity_kind,id),
                FOREIGN KEY(entity_kind,id) REFERENCES publication_artifacts(entity_kind,id)
                    ON DELETE CASCADE)""")
            db.executemany("""INSERT INTO feed_post_strategy VALUES('feed_post',?,?,?)
                ON CONFLICT(entity_kind,id) DO UPDATE SET revision=excluded.revision,
                strategy=excluded.strategy""", composition.strategies)
        return composition, receipt


def _published_destination(db, article):
    url = article["blocks"][0]["destination"]
    return db.execute("""SELECT 1 FROM publication_revisions r,
        json_each(r.payload, '$.blocks') b
        WHERE r.entity_kind='feed_post' AND json_extract(b.value, '$.destination')=?
        LIMIT 1""", (url,)).fetchone() is not None


def _public_copy_repeat(title, body, history):
    """Catch copied editorial output even when source references differ."""
    return (any(_semantic(title) == _semantic(post["title"])
                or _semantic(body) == _semantic(post["body"]) for post in history)
            or feed_semantics.published_repeat(title, "", "", body, history) is not None)


def _public_developments(db, plan, now, limit):
    """Bound lease-ordered fixed-channel developments by exact revision and URL."""
    from .publisher_feeds import article_items
    publisher_grants = {tuple(row) for row in db.execute("""
        SELECT id, revision FROM source_grants WHERE state='active'
        AND adapter_id='web-discovery' AND provider_id='publisher-feeds'""")}
    public_refs = {(e['record_id'], e['revision']) for e in plan.evidence
                   if e.get('web') and e['category'] == 'news'
                   and e['sensitivity'] == 'ordinary'
                   and (e['grant_id'], e['grant_revision']) in publisher_grants}
    candidates, refs, destinations = [], set(), set()
    learned = gen.learned_interests(db, now)
    for article in article_items(plan, now, interests=learned,
                                 include_why_change=False, require_verified=True):
        ref = article['sources'][0]
        key = ref['id'], ref['revision']
        destination = article['blocks'][0]['destination']
        if (key not in public_refs or key in refs or destination in destinations
                or article['artwork'] not in feed_recipe.ARTWORK
                or not 1 <= len(article['title']) <= feed_recipe.PUBLIC_SOURCE_HEADLINE_MAX
                or not 1 <= len(article['bodyMarkdown']) <= feed_recipe.PUBLIC_SOURCE_EXCERPT_MAX
                or _published_destination(db, article)):
            continue
        refs.add(key)
        destinations.add(destination)
        candidates.append(article)
    if learned:
        turns = {i.label: turn for turn, i in enumerate(interest_profile.take_turns(learned, now))}
        candidates.sort(key=lambda article: turns.get(article['_interest_label'], len(turns)))
        candidates = interest_profile.spread(candidates, lambda article: article['_interest_label'])
    return candidates[:limit]


def _run_public_feed(store, scope, plan, result, funnel, *, program_paths,
                     verify_isolation, edition_kind, timezone, max_items, seconds, sandbox, writer=None):
    """Author once outside the store lock, then reuse the atomic publication gate."""
    def finish(state, reason, *, digest=None):
        # No same-job inference retry after spending the edition budget.
        _record(store, scope, plan, state, reason, digest=digest)
        return _funnel_finish(result, funnel, state, reason)

    limit = min(max_items, feed_recipe.PUBLIC_MAX_ITEMS)
    if limit < 1:
        return finish('empty', 'no_public_development')
    try:
        with store.host_operation(scope) as db:
            _current, now = pub._scope_row(db)
            language = feed_recipe.public_language(feed_instructions.generation_language(db))
            candidates = _public_developments(db, plan, now, limit) if language is not None else []
    except Denied as denied:
        return finish('failed', 'publication_' + denied.code)
    if language is None:
        return finish('failed', 'feed_language_required')
    if not candidates:
        return finish('empty', 'no_public_development')
    sources = [(item['title'], item['bodyMarkdown']) for item in candidates]
    request = json.dumps(dict(protocol='coco-local-inference-v1', recipe='feed-public',
                              instructions=(feed_recipe.PUBLIC_AUTHOR_INSTRUCTIONS if writer
                                            else feed_recipe.PUBLIC_INSTRUCTIONS),
                              output_language=language, max_items=len(sources),
                              max_output_tokens=feed_recipe.PUBLIC_MAX_OUTPUT_TOKENS,
                              public_sources=[dict(source_index=index, headline=headline, excerpt=excerpt)
                                              for index, (headline, excerpt) in enumerate(sources)])).encode('utf-8')
    result['model_attempts'] = 1
    funnel.stage_begin('model')
    try:
        def local(body):
            return run_local(plan.runtime, program_paths, body,
                             verify_isolation=verify_isolation, seconds=max(1, seconds), sandbox=sandbox)
        if writer is None:
            raw = local(request)
        else:
            raw, result['writer'] = writer(request, seconds=max(1, seconds))
            if json.loads(raw)['items']:
                raw = public_writer.keep_language(raw, local(public_writer.language_request(raw, language)))
    except InferenceFailure as error:
        funnel.stage_end('model')
        result['model_failure'] = error.reason
        funnel.record_model_attempt(failure=error.reason)
        return finish('failed', error.reason)
    funnel.stage_end('model')
    digest = hashlib.sha256(raw).hexdigest()
    try:
        output = feed_recipe.validate_public_output(
            parse_output(raw), sources=sources,
            private_texts=tuple(e['text'] for e in plan.evidence if not e.get('web')))
    except ValueError:
        funnel.record_model_attempt(malformed=True)
        funnel.record_guard({'rejected_by_reason': {'public_writer_envelope': 1}})
        return finish('failed', 'output_rejected', digest=digest)

    writer_rejected = sum(output.rejected_by_reason.values())
    # No forwarded items is not an empty writer attempt if the adapter rejected output.
    funnel.record_model_attempt(items=output.emitted if output.emitted or not writer_rejected else None)
    funnel.model['public_writer'] = dict(requested=len(sources), **output.writer_counts)
    result['rejected'] = writer_rejected
    if not output.copies:
        funnel.record_guard({'rejected_by_reason': output.rejected_by_reason})
        if writer_rejected:
            return finish('failed', 'output_rejected', digest=digest)
        return finish('empty', 'no_output', digest=digest)

    public_copy = {}
    for index, copy in output.copies.items():
        ref = candidates[index]['sources'][0]
        public_copy[ref['id'], ref['revision']] = copy
    guard_stats = {}
    funnel.stage_begin('compose_publish')
    failure = None
    try:
        composition, receipt = _compose_and_publish(
            store, scope, plan, {'items': []}, surface='feed', edition_kind=edition_kind,
            timezone=timezone, max_items=limit, digest=digest, guard_stats=guard_stats,
            public_copy=public_copy, expected_language=language)
    except (Denied, ValueError) as error:
        failure = 'publication_' + error.code if isinstance(error, Denied) else 'output_rejected'
    funnel.stage_end('compose_publish')
    reasons = Counter(guard_stats.get('rejected_by_reason', {}))
    reasons.update(output.rejected_by_reason)
    funnel.record_guard(dict(guard_stats, rejected_by_reason=reasons))
    if failure:
        return finish('failed', failure, digest=digest)
    funnel.accepted = composition.accepted
    # Every validated index contributes at most one post; count repeats and
    # ranking drops even though the legacy Composition omits some on success.
    result['rejected'] += len(public_copy) - composition.accepted
    if receipt is None:
        return finish('empty', 'public_candidates_filtered', digest=digest)
    funnel.published = composition.accepted
    return _funnel_finish(result, funnel, 'published', None, receipt=receipt,
                          accepted=composition.accepted)

def _run_ideas(store, scope, plan, result, funnel, *, program_paths, verify_isolation,
               max_items, seconds, sandbox, writer):
    """Offer work around the owner's subjects: one model call, then the publication gate."""
    def finish(state, reason, *, digest=None):
        _record(store, scope, plan, state, reason, digest=digest)
        return _funnel_finish(result, funnel, state, reason)

    if writer is None:
        return finish("failed", "writer_unavailable")
    try:
        with store.host_operation(scope) as db:
            current = store.current_scope(db)
            _scope, now = pub._scope_row(db)
            language = feed_recipe.public_language(feed_instructions.generation_language(db))
            learned = gen.sync_learned_subjects(db, current)
            _live_ideas, _offered, offered, balance, _refused = _idea_history(db)
            subjects = _idea_subjects(db, plan, learned, balance, now)
            kinds = {g["root_kind"] for g in gen.list_granted_sources(db, current)}
    except Denied as denied:
        return finish("failed", "publication_" + denied.code)
    if language is None:
        return finish("failed", "feed_language_required")
    if not subjects:
        return finish("empty", "no_learned_subjects")
    tools = ["web research", "scheduled jobs"] + sorted(_TOOL_WORDS[k] for k in kinds if k in _TOOL_WORDS)
    request = json.dumps(dict(
        protocol="coco-local-inference-v1", recipe="ideas-authored",
        instructions=ideas_recipe.AUTHOR_INSTRUCTIONS, output_language=language,
        max_items=min(max_items, ideas_recipe.AUTHORED_MAX_ITEMS),
        max_output_tokens=ideas_recipe.AUTHORED_MAX_TOKENS,
        subjects=[dict(index=n, subject=topic, terms=list(terms), reason=reason)
                  for n, (topic, _record_row, reason, terms) in enumerate(subjects)],
        tools=tools, already_offered=offered[:40]), ensure_ascii=False).encode("utf-8")
    result["model_attempts"] = 1
    funnel.stage_begin("model")
    try:
        raw, result["writer"] = writer(request, seconds=max(1, seconds))
        items = json.loads(raw)["items"]
        if items:
            # Unreadable drafts fail their own check below, not the whole set.
            drafts = [dict(item, body=item["summary"]) for item in items
                      if ideas_recipe.authored_problem(item, subjects=len(subjects), tools=tools) is None]
            broken = [item for item in items
                      if ideas_recipe.authored_problem(item, subjects=len(subjects), tools=tools) is not None]
            if drafts:
                envelope = json.dumps(dict(items=drafts, counts=dict(wrong_language=0)), ensure_ascii=False)
                kept = json.loads(public_writer.keep_language(envelope, run_local(
                    plan.runtime, program_paths, public_writer.language_request(envelope, language),
                    verify_isolation=verify_isolation, seconds=max(1, seconds), sandbox=sandbox)))
                wrong, drafts = kept["counts"]["wrong_language"], kept["items"]
            else:
                wrong = 0
        else:
            drafts, broken, wrong = [], [], 0
    except InferenceFailure as error:
        funnel.stage_end("model")
        result["model_failure"] = error.reason
        funnel.record_model_attempt(failure=error.reason)
        return finish("failed", error.reason)
    funnel.stage_end("model")
    digest = hashlib.sha256(raw).hexdigest()
    funnel.record_model_attempt(items=len(items))
    if not items:
        return finish("empty", "no_output", digest=digest)
    rejected = Counter(wrong_language=wrong) if wrong else Counter()
    failure = receipt = None
    accepted = 0
    funnel.stage_begin("compose_publish")
    try:
        with store.host_operation(scope) as db:
            if feed_recipe.public_language(feed_instructions.generation_language(db)) != language:
                raise Denied("conflict")
            _scope, now = pub._scope_row(db)
            composition = compose_authored_ideas(db, plan, broken + drafts, subjects, tools, now=now,
                                                 language=language, rejected=rejected)
            if composition.publication is not None:
                receipt = pub.publish(db, store.current_scope(db), composition.publication,
                                      **gen.ports(plan, digest))
                accepted = composition.accepted
    except (Denied, ValueError) as error:
        failure = "publication_" + error.code if isinstance(error, Denied) else "output_rejected"
    funnel.stage_end("compose_publish")
    funnel.record_guard({"rejected_by_reason": dict(rejected)})
    result["rejected"] = sum(rejected.values())
    if failure:
        return finish("failed", failure, digest=digest)
    if receipt is None:
        return finish("failed", "output_rejected", digest=digest)
    funnel.accepted = funnel.published = accepted
    return _funnel_finish(result, funnel, "published", None, receipt=receipt, accepted=accepted)


def _run_surface_impl(store, surface, slot_key, *, program_paths, verify_isolation, edition_kind="manual",
                      timezone="UTC", max_items=MAX_ITEMS, seconds=60, sandbox=True, publisher=None,
                      recollect=None, collectors=None, web=None, user_instructions=None, writer=None):
    from .funnel import Funnel
    funnel = Funnel(surface)
    # Narrow-change scoping: an event-driven slot answers one
    # material change, so it composes at most two posts; the scheduled
    # edition remains the full one.
    if slot_key.startswith("event-"):
        max_items = min(max_items, 2)
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        job = gen.enqueue(db, store.current_scope(db), surface, slot_key)
    result = dict(outcome=None, reason=None, job_id=job["id"], run_id=None, receipt=None,
                  accepted=0, rejected=0, publisher=None,
                  recollection=None, collectors=None,
                  web_discovery=None, model_attempts=0, model_failure=None)
    if job["state"] in ("succeeded", "empty", "cancelled"):
        outcome = "replayed" if job["state"] == "succeeded" else job["state"]
        return _funnel_finish(result, funnel, outcome, job["reason"])
    if surface == "feed" and (recollect is not None
                              or collectors is not None
                              or publisher is not None
                              or web is not None):
        # Fresh evidence joins this edition: re-collect already-granted
        # memory/document sources first, then grant-gated MCP families,
        # then publisher channels (whose signal selection then sees the
        # refreshed local evidence). A replayed slot never refetches.
        # Every stage is failure-isolated and preserves last evidence.
        if recollect is not None:
            def _recollect():
                try:
                    return recollect_granted(store, recollect)
                except Exception:
                    return [dict(status="unavailable", preserved=True)]
            result["recollection"] = funnel.timed("recollection",
                                                  _recollect)
            funnel.record_recollection(result["recollection"])
        if collectors is not None:
            def _collectors():
                try:
                    return collect_collectors(store, collectors)
                except Exception:
                    return [dict(status="unavailable", preserved=True)]
            result["collectors"] = funnel.timed("collectors", _collectors)
            funnel.record_collectors(result["collectors"])
        if web is not None:
            # Generic discovery after fresh local evidence, before
            # publisher channels; failure-isolated like every stage.
            def _web():
                try:
                    return web(store)
                except Exception:
                    return dict(mode="unavailable", candidates=0)
            result["web_discovery"] = funnel.timed("web_discovery", _web)
            funnel.record_discovery("web", result["web_discovery"])
        if publisher is not None:
            result["publisher"] = funnel.timed(
                "publisher", lambda: _collect_publisher(
                    store, publisher, require_verified=len(program_paths or ()) == 1))
            funnel.record_discovery("publisher", result["publisher"])
        # Collection may have rotated nothing, but re-read the scope so the
        # lease fences on the current epoch, not the pre-collection one.
        scope = store.worker_scope()
    # Standing Feed instructions: the DB value saved from the app wins;
    # the caller's settings-file value is only a fallback for hosts that
    # have never received a settings_update.
    standing = ""
    if surface == "feed":
        with store.host_operation(scope) as db:
            standing = feed_instructions.generation_instructions(db)
        if not standing and isinstance(user_instructions, str):
            standing = user_instructions
    # The disposable interpreter+script fixtures keep the original Ideas contract.
    authored_ideas = surface == "ideas" and len(program_paths or ()) == 1
    selection_stats = {}
    funnel.stage_begin("lease")
    try:
        with store.host_operation(scope) as db:
            if authored_ideas and not gen.sync_learned_subjects(db, store.current_scope(db)):
                # Never fall back to restating a private record as an idea.
                funnel.stage_end("lease")
                return _funnel_finish(result, funnel, "empty", "no_learned_subjects")
            plan = gen.lease(db, store.current_scope(db), job["id"],
                             stats=selection_stats)
    except Denied as denied:
        funnel.stage_end("lease")
        funnel.record_bucketed(selection_stats)
        outcome = {"unavailable": "unavailable", "conflict": "busy"}.get(denied.code, "failed")
        return _funnel_finish(result, funnel, outcome, denied.code)
    funnel.stage_end("lease")
    if plan is None:
        funnel.record_bucketed(selection_stats)
        return _funnel_finish(result, funnel, "empty",
                              "insufficient_evidence")
    result["run_id"] = plan.run_id
    funnel.record_bucketed(
        getattr(plan, "selection_stats", None) or selection_stats,
        plan.evidence)
    if authored_ideas:
        return _run_ideas(store, scope, plan, result, funnel, program_paths=program_paths,
                          verify_isolation=verify_isolation, max_items=max_items, seconds=seconds,
                          sandbox=sandbox, writer=writer)
    # The disposable interpreter+script fixtures keep the original contract
    # (including the security tests). Production uses a single pinned binary;
    # a missing locale or incompatible adapter must never select legacy Feed.
    fixture_feed = (len(program_paths or ()) == 2
                    and (plan.runtime.get("provider_id"), plan.runtime.get("model_id"))
                    == ("fixture-local", "fixture-model"))
    if surface == "feed" and not fixture_feed:
        return _run_public_feed(store, scope, plan, result, funnel,
                                program_paths=program_paths, verify_isolation=verify_isolation,
                                edition_kind=edition_kind, timezone=timezone, max_items=max_items,
                                seconds=seconds, sandbox=sandbox, writer=writer)
    # Seeds + pairs formed from the leased evidence (counts only):
    # seed records are the synthesis starting points, bundles are the
    # primary+supporting pairs the model is actually offered.
    local_evidence = [e for e in plan.evidence if not e.get("web")]
    try:
        from collections import Counter as _Counter
        seed_rows = [e for e in local_evidence
                     if e.get("category")
                     in feed_semantics.SEED_CATEGORIES]
        signals = specificity.extract_signals(local_evidence)
        derived = feed_semantics.derived_entity_signals(signals)
        funnel.record_seeds(
            seed_records=len(seed_rows),
            by_category=_Counter(e.get("category") for e in seed_rows),
            signals=len(signals), derived=len(derived))
        bundles = evidence_bundles.build_bundles(
            local_evidence, max_bundles=max_items)
        funnel.record_pairs(
            bundles=len(bundles),
            bundle_pairs=sum(max(0, len(b.get("references") or ()) - 1)
                             for b in bundles))
    except Exception:
        pass    # funnel counts must never fail the edition
    # Model stage budget: ``seconds`` covers all attempts. The first
    # attempt gets the larger share; guard-repair retries (feed only,
    # at most two) split what remains, each with a floor so a slow
    # first attempt cannot starve repair entirely. A deadline or
    # runtime failure is not all-or-nothing: deterministic article
    # posts (publisher/web evidence already leased) still compose
    # and publish from an empty model payload, and only an edition
    # with nothing at all records the model failure.
    import time as _time
    model_started = _time.monotonic()
    model_deadline = model_started + max(1, seconds)
    funnel.deadline["model_budget_s"] = max(1, seconds)
    payload, raw, failure = None, b"", None
    accumulated_items = []
    repair = None
    # Published history steers every attempt (exclusions in the
    # request) and gates acceptance in the guard; titles rejected
    # during this run join the exclusions so repair cannot loop on
    # the same greedy repeat. Failure-isolated: no history, no block.
    published_history, extra_exclusions = [], []
    if surface == "feed":
        try:
            with store.host_operation(scope) as db:
                # This slot's own previous posts are recomposition,
                # not repeats: exempt them exactly as compose_feed
                # does, or a same-slot rerun could never republish.
                owner = _claim_owner(db, "feed:slot:" + plan.slot_key)
                own = []
                if owner and _live(db, "feed_edition", owner[1]):
                    row = db.execute(
                        "SELECT payload FROM publication_revisions WHERE "
                        "entity_kind='feed_edition' AND id=? AND "
                        "revision=?",
                        (owner[1], _live(db, "feed_edition", owner[1]))
                    ).fetchone()
                    own = [pid for pid in json.loads(row[0])["post_ids"]
                           if _live(db, "feed_post", pid)]
                published_history = fb.published_history(
                    db, exclude_ids=own)
        except Exception:
            published_history = []
    max_attempts = 3 if surface == "feed" else 1
    funnel.stage_begin("model")
    for attempt in range(max_attempts):
        remaining = model_deadline - _time.monotonic()
        if attempt and remaining < 5:
            funnel.deadline.update(
                exceeded=True, stage_at_deadline="model_repair")
            funnel.mark_partial("deadline_before_repair")
            break
        budget = remaining if attempt == max_attempts - 1 else \
            max(5.0, remaining * (0.6 if attempt == 0 else 0.5))
        result["model_attempts"] = attempt + 1
        try:
            effective_history = published_history + [
                dict(title=t) for t in extra_exclusions]
            raw = run_local(
                plan.runtime, program_paths,
                build_request(plan, max_items, repair=repair,
                              user_instructions=standing,
                              published_history=effective_history),
                verify_isolation=verify_isolation,
                seconds=max(1, int(budget)), sandbox=sandbox)
        except InferenceFailure as error:
            failure = error
            funnel.record_model_attempt(failure=error.reason,
                                        repair=bool(attempt))
            if error.reason == "deadline_exceeded":
                funnel.deadline.update(exceeded=True,
                                       stage_at_deadline="model")
            break
        try:
            payload = parse_output(raw)
        except ValueError:
            failure = None
            payload = None
            funnel.record_model_attempt(malformed=True,
                                        repair=bool(attempt))
            break       # malformed envelope: composition decides
        items = payload.get("items") if type(payload) is dict else None
        funnel.record_model_attempt(
            items=len(items) if type(items) is list else 0,
            repair=bool(attempt))
        if surface == "feed" and type(items) is list:
            # Merge across fill/repair attempts: a later attempt
            # must not discard joins an earlier attempt earned.
            seen = {(str(i.get("semanticSubject", "")).casefold(),
                     str(i.get("semanticUpdate", "")).casefold())
                    for i in accumulated_items if type(i) is dict}
            for item in items:
                if type(item) is not dict:
                    continue
                key = (str(item.get("semanticSubject", "")).casefold(),
                       str(item.get("semanticUpdate", "")).casefold())
                # Near-duplicate of an already-kept item (reworded
                # same join) never enters the merged payload.
                if key not in seen and not feed_semantics.published_repeat(
                        item.get("title"), item.get("semanticSubject"),
                        item.get("semanticUpdate"),
                        item.get("bodyMarkdown"), accumulated_items):
                    seen.add(key)
                    accumulated_items.append(item)
            payload = dict(payload,
                           items=accumulated_items[:max_items])
        if surface != "feed":
            break
        guard_attempt = {}
        # Fill repair may run on every remaining attempt (bounded
        # by max_attempts and the model deadline): one fill that
        # raised the edition from one post to two used to end the
        # stage with an attempt still unused.
        _accepted, repair = _guard_feedback(
            plan, payload, max_items, stats=guard_attempt,
            allow_fill=attempt < max_attempts - 1,
            published_history=effective_history, attempt=attempt)
        funnel.record_guard_attempt(guard_attempt)
        # Prune repeats the guard just named so they stop occupying
        # slots, and exclude their titles from every later attempt:
        # repair varies (rotated pairs + growing exclusions + attempt
        # number) instead of repeating the identical greedy call.
        accumulated_items = _prune_repeat_items(
            accumulated_items, effective_history)
        payload = dict(payload, items=accumulated_items[:max_items])
        if repair is None:
            break
        for entry in repair.get("rejected") or ():
            title = (entry.get("title") or "").strip()
            if title and title not in extra_exclusions:
                extra_exclusions.append(title[:160])
        extra_exclusions = extra_exclusions[:12]
        # else: loop with the guard's reasons fed back to the model.
    funnel.stage_end("model")
    funnel.deadline["model_elapsed_ms"] = int(
        (_time.monotonic() - model_started) * 1000)
    funnel.deadline["remaining_ms"] = int(
        (model_deadline - _time.monotonic()) * 1000)
    if failure is not None:
        # Recorded even when an earlier payload survives: a repair
        # deadline/crash must not vanish from the receipt.
        result["model_failure"] = failure.reason
        funnel.mark_partial("model_" + failure.reason)
    # Model join pairs in the surviving payload (counts only).
    if type(payload) is dict and type(payload.get("items")) is list:
        try:
            by_id = {e["record_id"]: e for e in plan.evidence}
            joins = seed_joins = 0
            for item in payload["items"]:
                if type(item) is not dict:
                    continue
                cited = [by_id[s["id"]] for s in item.get("sources") or ()
                         if type(s) is dict and s.get("id") in by_id]
                if len({e["record_id"] for e in cited}) >= 2:
                    joins += 1
                    categories = {e.get("category") for e in cited}
                    if categories & feed_semantics.SEED_CATEGORIES and \
                            categories - feed_semantics.SEED_CATEGORIES:
                        seed_joins += 1
            funnel.record_pairs(
                bundles=funnel.pairs["bundles"],
                bundle_pairs=funnel.pairs["bundle_pairs"],
                model_join_items=joins, seed_join_items=seed_joins)
        except Exception:
            pass
    if payload is None:
        # Partial publish: deterministic article posts compose from
        # leased web evidence whatever the model did -- deadline,
        # crash, malformed envelope, or a non-retryable config/trust
        # failure. Only an edition with nothing publishable at all
        # keeps the model failure's original retry semantics.
        has_web = surface == "feed" and any(
            e.get("web") for e in plan.evidence)
        if not has_web:
            if failure is not None:
                _record(store, scope, plan, "failed", failure.reason,
                        retryable=failure.retryable)
                return _funnel_finish(result, funnel, "failed",
                                      failure.reason)
            _record(store, scope, plan, "failed", "output_rejected",
                    digest=hashlib.sha256(raw).hexdigest())
            return _funnel_finish(result, funnel, "failed",
                                  "output_rejected")
        payload = {"items": []}     # articles may still publish
        result["model_failure"] = failure.reason if failure else \
            "output_rejected"
        funnel.mark_partial("model_" + result["model_failure"])
    digest = hashlib.sha256(raw).hexdigest()
    guard_stats = {}
    funnel.stage_begin("compose_publish")
    try:
        composition, receipt = _compose_and_publish(
            store, scope, plan, payload, surface=surface,
            edition_kind=edition_kind, timezone=timezone,
            max_items=max_items, digest=digest, guard_stats=guard_stats)
    except ValueError:
        funnel.record_guard(guard_stats)
        # Partial publish: a rejected model payload must not take
        # deterministic article posts down with it. The failed
        # transaction rolled back; retry articles-only in a fresh
        # one. Nothing publishable -> original failure semantics.
        fallback = None
        if surface == "feed" and payload.get("items"):
            fallback_stats = {}
            try:
                fallback, receipt = _compose_and_publish(
                    store, scope, plan, {"items": []}, surface=surface,
                    edition_kind=edition_kind, timezone=timezone,
                    max_items=max_items, digest=digest,
                    guard_stats=fallback_stats)
            except (ValueError, Denied):
                fallback, receipt = None, None
            if fallback is not None and receipt is not None:
                composition = fallback
                guard_stats = fallback_stats
                result["model_failure"] = result["model_failure"] or \
                    "output_rejected"
                funnel.mark_partial("compose_output_rejected")
            else:
                fallback = None
        if fallback is None:
            funnel.stage_end("compose_publish")
            _record(store, scope, plan, "failed", "output_rejected",
                    digest=digest)
            return _funnel_finish(result, funnel, "failed",
                                  "output_rejected")
    except Denied as denied:
        funnel.stage_end("compose_publish")
        funnel.record_guard(guard_stats)
        _record(store, scope, plan, "failed", "publication_" + denied.code, digest=digest)
        return _funnel_finish(result, funnel, "failed",
                              "publication_" + denied.code)
    funnel.stage_end("compose_publish")
    funnel.record_guard(
        getattr(composition, "stats", None) or guard_stats)
    funnel.accepted = composition.accepted
    if receipt is None:
        if result.get("model_failure"):
            # Articles existed but none composed, and the model
            # failed: that is a failure worth retrying, not an
            # honest empty edition.
            reason = result["model_failure"]
            _record(store, scope, plan, "failed", reason,
                    retryable=reason != "output_rejected",
                    digest=digest)
            return _funnel_finish(result, funnel, "failed", reason,
                                  rejected=composition.rejected)
        _record(store, scope, plan, "empty", "no_output", digest=digest)
        return _funnel_finish(result, funnel, "empty", "no_output",
                              rejected=composition.rejected)
    funnel.published = composition.accepted
    return _funnel_finish(result, funnel, "published", None,
                          receipt=receipt, accepted=composition.accepted,
                          rejected=composition.rejected)
