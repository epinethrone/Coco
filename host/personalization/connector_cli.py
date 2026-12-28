"""Local Coco connector administration, shadow trials, and scheduled Feed runs.

Run in the installed Hermes interpreter. A trial verifies live grants before
all provider reads and writes evidence, model output and receipts exclusively
to a new, unpaired, temporary profile. Scheduled runs use the live profile
and an explicitly selected connector manifest, never the temporary store.
"""

import argparse
from collections import Counter
from dataclasses import replace
import json
import logging
from pathlib import Path
import tempfile

from personalization import regions
from personalization.mcp_collectors import PERSONAL_PROVIDER
from . import admin, collector_adapters as adapters, generation as gen
from . import publication as pub
from . import generation_pipeline as pipe, generation_runtime as runtime, public_writer

# These are the provider/family pairs implemented by the existing native
# adapters, not a discovery-based grant or an arbitrary MCP routing table.
NATIVE = frozenset({("mail", "outlook-mcp"),
                    ("home", "home-assistant-mcp")} | {
    (kind, PERSONAL_PROVIDER)
    for kind in ("mail", "calendar", "reminders", "messages", "contacts", "notes")
})

# Device-synced families: grantable here, but never host-polled. The
# iPhone reads HealthKit on-device and syncs bounded aggregates to
# device_health.ingest; there is no server tool to call on a schedule.
DEVICE = frozenset({("health", "iphone-device")})

# Bounded generation attempts per scheduled slot (see scheduled()).
SCHEDULED_ATTEMPTS = 3


def grant_connector(store, spec):
    """Use the real local-admin grant and root APIs; never repair a mismatch."""
    kind, provider = spec["kind"], spec["provider"]
    if (kind, provider) not in NATIVE | DEVICE:
        raise ValueError("native_binding_unavailable")
    source = f"feed-{kind}-{provider}"
    root = f"{source}-root"
    row = store.db.execute(
        "SELECT * FROM source_grants WHERE source_id=? AND state='active'", (source,)
    ).fetchone()
    if row is not None:
        grant = store._grant_wire(row)
        if grant["root_binding_id"] != root or not pipe._mcp_authorize(
                store, grant, kind, provider)(kind, provider):
            raise PermissionError("existing_grant_mismatch")
        return grant
    grant = store.grant_verified(
        source_id=source, adapter_id=spec["adapter"], provider_id=provider,
        root_binding_id=root, operations=spec["operations"],
        allowed_sensitivity=[spec["sensitivity"]])
    try:
        pipe.bind_mcp_root(store, grant, kind, provider, verify_local=store.verify_local)
    except Exception:
        store.revoke_grant_verified(grant["id"], grant["revision"])
        raise
    return grant


def restricted_config(name, config, admitted):
    """Restrict an existing Hermes entry without widening its tool filter."""
    if config is None or not admitted:
        return None
    return dict(config, tools={"include": sorted(admitted)}, lazy=False,
                sampling={"enabled": False}, elicitation={"enabled": False},
                timeout=12)


def native_reader():
    from tools.mcp import manager, transport
    from tools.mcp.handlers import _make_tool_filter
    from tools.mcp.models import mcp_server_enabled

    def discover(*, allowed_mcp_names):
        server, = allowed_mcp_names
        with manager._owner_secret_scope():
            config = transport._load_mcp_config().get(server)
        if not config or not mcp_server_enabled(config):
            return []
        allows = _make_tool_filter(server, config)
        allowed = {tool for name, tool in adapters._NATIVE_TOOLS
                   if name == server and allows(tool)}
        scoped = restricted_config(server, config, allowed)
        return manager.register_mcp_servers({server: scoped}) if scoped else []

    def call(server, tool, args, *, authorized):
        return adapters.call_hermes_read(server, tool, args, authorized=authorized,
                                         discover=discover)
    return call


def configured_entries(path):
    with path.open("rb") as config:
        data = config.read(16385)
    if len(data) > 16384:
        raise ValueError("connector_config_too_large")
    entries = admin.validate_collector_config(json.loads(data))["collectors"]
    if len(entries) > 16 or any(entry["binding"] is not None for entry in entries):
        raise ValueError("unsupported_connector_config")
    return entries


def provision(store, entries):
    result = []
    for entry in entries:
        kind, provider = entry["kind"], entry["provider"]
        row = dict(kind=kind, provider=provider, granted=False)
        if (kind, provider) not in NATIVE | DEVICE:
            row["failure"] = "no_bounded_native_binding"
        else:
            try:
                grant_connector(store, admin.grant_source_spec(kind, provider))
                row["granted"] = True
            except Exception as error:
                row["failure"] = type(error).__name__
        result.append(row)
    return result


def trial(live, shadow, entries, program, *, native_read):
    live_grants = {(row["root_kind"], row["provider_id"]): row["grant_id"]
                   for row in pipe.granted_sources(live)
                   if row["adapter_id"] == "mcp-readonly"}
    shadow_grants = {}
    for entry in entries:
        kind, provider = entry["kind"], entry["provider"]
        if (kind, provider) in NATIVE and (kind, provider) in live_grants:
            shadow_grants[kind, provider] = grant_connector(
                shadow, admin.grant_source_spec(kind, provider))["id"]
    summaries = []
    for entry in entries:
        kind, provider = entry["kind"], entry["provider"]
        grant_id = live_grants.get((kind, provider))
        if (kind, provider) not in NATIVE or not grant_id:
            summaries.append(dict(kind=kind, provider=provider, status="not_collected",
                                  records=0, reason="no_bounded_native_binding" if
                                  (kind, provider) not in NATIVE else "no_live_grant"))
            continue
        try:
            live_row = live.db.execute("SELECT * FROM source_grants WHERE id=?", (grant_id,)).fetchone()
            live_gate = pipe._mcp_authorize(live, live._grant_wire(live_row), kind, provider)
            shadow_row = shadow.db.execute("SELECT * FROM source_grants WHERE id=?",
                                           (shadow_grants[kind, provider],)).fetchone()
            grant = shadow._grant_wire(shadow_row)
            read_failure = None

            def read(server, tool, arguments, *, authorized):
                nonlocal read_failure
                try:
                    return native_read(server, tool, arguments, authorized=authorized)
                except Exception as error:
                    read_failure = type(error).__name__
                    raise

            summary = pipe.collect_mcp(shadow, grant, kind, provider, None,
                                       limit=entry["limit"], native_dispatch=True,
                                       native_read=read, live_authorize=live_gate)
            if read_failure and summary["status"] == "unavailable":
                summary["read_failure"] = read_failure
            summaries.append(summary)
        except Exception as error:
            summaries.append(dict(kind=kind, provider=provider, status="unavailable",
                                  records=0, reason=type(error).__name__))
    with shadow.host_operation(shadow.worker_scope()) as db:
        gen.register_runtime(db, shadow.current_scope(db), provider_id="apple-foundation",
                             model_id="foundation", program_digests=[runtime.program_digest(program)[0]],
                             verify_local=shadow.verify_local)
    result = pipe.run_surface(shadow, "feed", "connector-shadow", program_paths=[program],
                              verify_isolation=lambda record: (record["provider_id"], record["model_id"])
                              == ("apple-foundation", "foundation"), sandbox=True,
                              timezone=regions.timezone_name(), max_items=4)
    db = shadow.db
    used_categories = dict(db.execute("""SELECT e.category, count(*) FROM generation_run_evidence x
        JOIN evidence_records e ON e.id=x.record_id AND e.revision=x.revision
        WHERE x.run_id=? GROUP BY e.category""", (result["run_id"],)))
    post_categories, actions = Counter(), Counter()
    grounded = 0
    for payload, in db.execute("""SELECT r.payload FROM publication_artifacts a
        JOIN publication_revisions r ON r.sequence=a.sequence WHERE a.entity_kind='feed_post'"""):
        post = json.loads(payload)
        post_categories.update([post["category"]])
        actions.update([(post.get("action") or {}).get("kind", "none")])
        grounded += bool(post["sources"] and post["why"])
    return dict(collection=summaries, edition={**{key: result.get(key) for key in
                ("outcome", "reason", "accepted", "rejected",
                 "model_attempts", "model_failure", "funnel",
                 "empty_reason", "partial")}, "selected": used_categories,
                "categories": dict(post_categories), "actions": dict(actions),
                "posts_with_sources_and_why": grounded},
                paired_devices=db.execute("SELECT count(*) FROM enrollments").fetchone()[0])


def grant_project(selection, store, directory, *, load_sources, write_sources):
    """Enroll just the existing bounded project-index collector."""
    from personalization.collector_primitives import PROJECT_INDEX_CATEGORY

    source = "feed-project-index"
    root_id = "feed-project-index-root"
    source_map = load_sources(selection.store_root)
    mapping = dict(kind="document", root=str(directory), category=PROJECT_INDEX_CATEGORY,
                   files={"registry": "Projects index.md"})
    if root_id in source_map and source_map[root_id] != mapping:
        raise ValueError("different_project_root_already_configured")
    row = store.db.execute("SELECT * FROM source_grants WHERE source_id=? AND state='active'",
                           (source,)).fetchone()
    if row is not None:
        if source_map.get(root_id) != mapping:
            raise ValueError("unmatched_existing_project_grant")
        grant = store._grant_wire(row)
    else:
        grant = store.grant_verified(source_id=source, root_binding_id=root_id,
                                     adapter_id="local-files", provider_id="local-documents",
                                     operations=["read", "index", "synthesize"],
                                     allowed_sensitivity=["ordinary", "personal"])
        try:
            pipe.bind_root(store, grant, str(directory), "document",
                           admin_allowed=lambda *_: True, verify_local=store.verify_local)
            write_sources(selection.store_root, {**source_map, root_id: mapping})
        except Exception:
            store.revoke_grant_verified(grant["id"], grant["revision"])
            raise
    descriptors = pipe.build_recollection(store, pipe.granted_sources(store), {root_id: mapping},
                                         live_grant=lambda _: grant, enabled=lambda _: True)
    counts, = pipe.recollect_granted(store, descriptors)
    return {"granted": True, **counts}


def learn_first(store, registry, settings, program, native_read, seconds=300):
    """Read a little more granted history before an edition. It resumes where it
    stopped, and a failure leaves the interests already learned in place."""
    if settings.get("enabled") is not True or settings.get("feed_enabled") is not True:
        return
    from . import interest_history
    try:
        interest_history.learn(
            store, registry=registry, native_read=native_read, program=program, seconds=seconds,
            verify_isolation=lambda record: (record["provider_id"], record["model_id"])
            == ("apple-foundation", "foundation"))
    except Exception:
        return


def scheduled(store, entries, program, slot, timezone, max_items, *, registry, settings,
              topics, native_read, max_attempts=SCHEDULED_ATTEMPTS):
    """Keep the existing generation path and add only admitted native sources."""
    if settings.get("enabled") is not True or settings.get("feed_enabled") is not True:
        from .funnel import empty_snapshot
        funnel = empty_snapshot("unavailable", "feed_disabled")
        return {"outcome": "unavailable", "reason": "feed_disabled",
                "funnel": funnel, "empty_reason": funnel["empty_reason"],
                "partial": False}

    def live_grant(grant_id):
        row = store.db.execute("SELECT * FROM source_grants WHERE id=? AND state='active'",
                               (grant_id,)).fetchone()
        return store._grant_wire(row) if row is not None else None

    grants = pipe.granted_sources(store)
    recollect = pipe.build_recollection(store, grants, registry, live_grant=live_grant,
                                        enabled=lambda _: settings.get("enabled") is True)
    descriptors = admin.build_collectors(
        grants, [entry for entry in entries if (entry["kind"], entry["provider"]) in NATIVE],
        transport=None, live_grant=live_grant, native_kinds={kind for kind, _ in NATIVE})
    for descriptor in descriptors:
        if descriptor.get("grant") is not None:
            descriptor["native_read"] = native_read
    row = store.db.execute("SELECT id FROM source_grants WHERE source_id=? AND state='active'",
                           ("publisher-feeds",)).fetchone()
    # An empty topic list is "no explicit subscription", i.e. the
    # signal-driven auto-selection publisher_feeds.collect performs
    # for topics=None. Passing () through made collect refuse
    # (forbidden) and the stage degrade to unavailable -- the
    # publisher path silently never exercised in scheduled mode.
    publisher = {"grant": live_grant(row[0]),
                 "topics": topics or None} if row is not None else None
    # Generic web-search discovery: only under its own
    # explicit grant, failure-isolated, counts only in the outcome.
    # No grant means no search ever leaves the host. It runs as a
    # pre-lease stage inside run_surface, AFTER recollection and
    # collectors, so seed queries derive from this edition's fresh
    # evidence instead of the previous edition's.
    web = None
    row = store.db.execute("SELECT id FROM source_grants WHERE source_id=? AND state='active'",
                           ("web-search",)).fetchone()
    if row is not None and live_grant(row[0]) is not None:
        grant = live_grant(row[0])

        def web_stage(stage_store, grant=grant):
            from . import web_discovery
            found = web_discovery.collect(stage_store, grant)
            # Never strip stage counts: the funnel receipt (and the
            # zero-yield diagnosis) is built from this summary.
            return {name: found.get(name) for name in
                    ("mode", "queries", "seed_queries", "candidates",
                     "rejected", "rejected_candidates", "trusted_dating",
                     "backfill_candidates", "counts")}
        web = web_stage
    def attempt(slot_key, *, stages):
        return pipe.run_surface(
            store, "feed", slot_key, program_paths=[program],
            verify_isolation=lambda record: (record["provider_id"], record["model_id"])
            == ("apple-foundation", "foundation"), sandbox=True,
            edition_kind="manual", timezone=timezone, max_items=max_items,
            publisher=publisher if stages else None,
            recollect=recollect if stages else None,
            collectors=descriptors if stages else None,
            web=web if stages else None,
            user_instructions=settings.get("feed_instructions"), writer=public_writer.author)

    # Retry only an explicit pre-inference lease miss, without refetching.
    # Once the writer can have spent the edition's 1800 tokens, even a
    # declined, rejected, or failed response must end this scheduled run.
    outcome = attempt(slot, stages=True)
    attempts = 1
    attempt_limit = max(1, min(SCHEDULED_ATTEMPTS, int(max_attempts)))
    while (outcome.get("outcome") == "empty"
           and outcome.get("reason") == "insufficient_evidence"
           and outcome.get("model_attempts") == 0
           and attempts < attempt_limit):
        attempts += 1
        retry = attempt(f"{slot}-r{attempts}", stages=False)
        # Keep the first attempt's collection summaries: the retry
        # deliberately refetched nothing, so its None summaries would
        # erase the scheduled receipt. The funnel merges the same
        # way: attempt-1 queries/discovery counts survive into the
        # final receipt instead of reading as zero.
        for name in ("recollection", "collectors", "publisher", "web_discovery"):
            if retry.get(name) is None:
                retry[name] = outcome.get(name)
        from .funnel import merge_snapshots
        merged_funnel = merge_snapshots(
            outcome.get("funnel"), retry.get("funnel"))
        if merged_funnel:
            retry["funnel"] = merged_funnel
            retry["empty_reason"] = merged_funnel.get("empty_reason")
            retry["partial"] = merged_funnel.get("partial", False)
        outcome = retry
    # Publisher/web summaries are part of the outcome: without them a
    # zero-post scheduled run is undiagnosable (local_only vs
    # unavailable vs all-rejected looked identical).
    # funnel/empty_reason/partial ride whole: stripping them here is
    # how zero-yield runs stayed silent in the scheduled log.
    result = {name: outcome.get(name) for name in
              ("outcome", "reason", "accepted", "rejected",
               "recollection", "collectors", "publisher",
               "web_discovery", "model_attempts", "model_failure", "writer",
               "funnel", "empty_reason", "partial")}
    result["scheduled_attempts"] = attempts
    return result


IDEAS_EVERY_MS = 20 * 3600000   # one set a day; a failed one is tried again at the next run


def scheduled_ideas(store, program, slot, *, settings, writer=public_writer.author_ideas,
                    verify_isolation=lambda record: (record["provider_id"], record["model_id"])
                    == ("apple-foundation", "foundation"), sandbox=True):
    """A daily set of ideas beside the Feed. Its failure never affects the Feed."""
    if settings.get("enabled") is not True or settings.get("ideas_enabled") is not True:
        return dict(outcome="unavailable", reason="ideas_disabled")
    try:
        with store.host_operation(store.worker_scope()) as db:
            now = pub._scope_row(db)[1]
            last = db.execute("SELECT MAX(started_ms) FROM generation_runs "
                              "WHERE surface='ideas' AND state='published'").fetchone()[0]
        if last is not None and now - last < IDEAS_EVERY_MS:
            return dict(outcome="skipped", reason="recent_set")
        outcome = pipe.run_surface(store, "ideas", slot, program_paths=[program], sandbox=sandbox,
                                   verify_isolation=verify_isolation, max_items=4, seconds=90, writer=writer)
    except Exception as error:
        return dict(outcome="failed", reason=getattr(error, "code", None) or type(error).__name__)
    result = {name: outcome.get(name) for name in
              ("outcome", "reason", "accepted", "rejected", "model_attempts", "model_failure", "writer")}
    result["rejected_by_reason"] = (outcome.get("funnel") or {}).get("guard", {}).get("rejected_by_reason", {})
    return result


def grant_web(store):
    """Enroll generic web-search discovery under its own explicit grant.

    Same shape as the publisher-feeds grant (web-discovery adapter,
    ordinary sensitivity, web root) with provider ``web-search``;
    scheduled runs search only while this grant is active.
    """
    source, root = "web-search", "web-search-root"
    row = store.db.execute(
        "SELECT * FROM source_grants WHERE source_id=? AND state='active'",
        (source,)).fetchone()
    if row is not None:
        grant = store._grant_wire(row)
        if grant["root_binding_id"] != root:
            raise PermissionError("existing_grant_mismatch")
        return {"granted": True, "existing": True}
    grant = store.grant_verified(
        source_id=source, adapter_id="web-discovery",
        provider_id="web-search", root_binding_id=root,
        operations=["discover", "read", "index", "synthesize"],
        allowed_sensitivity=["ordinary"])
    try:
        pipe.bind_web_discovery(store, grant, verify_local=store.verify_local)
    except Exception:
        store.revoke_grant_verified(grant["id"], grant["revision"])
        raise
    return {"granted": True, "existing": False}


def _backup_store(store, store_root):
    """Stamped private backup of the store database; returns its path."""
    import os
    import sqlite3
    from datetime import datetime
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup_dir = Path(store_root).parent / f"store.bak-{stamp}"
    backup_dir.mkdir(mode=0o700)
    dest = sqlite3.connect(backup_dir / "scope-v1.sqlite3")
    try:
        store.db.backup(dest)
    finally:
        dest.close()
    os.chmod(backup_dir / "scope-v1.sqlite3", 0o600)
    return str(backup_dir)


def purge_legacy(store, store_root, *, dry_run=False):
    """Tombstone legacy deterministic/restatement posts in the live store.

    A stamped backup of the store database is written first (SQLite
    backup API, private modes) unless this is a dry run, which writes
    nothing at all. The purge itself is one host transaction; the
    remove rows it allocates propagate to devices by delta sync.
    """
    result = {}
    if not dry_run:
        result["backup"] = _backup_store(store, store_root)
    with store.host_operation(store.worker_scope()) as db:
        result.update(pub.purge_legacy_restatements(
            db, store.current_scope(db), dry_run=dry_run))
    return result


def backfill_heroes(store, store_root, *, dry_run=False, load=None):
    """Give already-published picture-less publisher posts their hero.

    Fetches only the fixed channel feeds a live picture-less post
    actually came from, under the existing publisher-feeds grant
    (checked before any fetch; no grant, no fetch), then revises those
    same posts backwards via publication.backfill_hero_images. Posts
    whose feed carries no picture gain an honest expires_at instead.
    Backup first unless dry_run, exactly like purge_legacy.
    """
    import json as _json
    from . import publisher_feeds
    row = store.db.execute(
        "SELECT id FROM source_grants WHERE source_id=? AND state='active'",
        ("publisher-feeds",)).fetchone()
    if row is None:
        return {"applied": False, "reason": "no_publisher_grant",
                "hero": [], "aged": [], "no_image": []}
    grant_row = store.db.execute(
        "SELECT * FROM source_grants WHERE id=? AND state='active'",
        (row[0],)).fetchone()
    grant = store._grant_wire(grant_row)
    # Which channels do live picture-less posts need? Block title is
    # the publisher name the registry maps back to a topic.
    topics = []
    for (payload,) in store.db.execute(
            """SELECT r.payload FROM publication_artifacts a
               JOIN publication_revisions r ON r.entity_kind=a.entity_kind
                 AND r.id=a.id AND r.revision=a.revision
               WHERE a.entity_kind='feed_post'"""):
        entity = _json.loads(payload)
        block = pub._pictureless_publisher_block(entity)
        if block is None:
            # Ageing-only posts still need their channel fetched so a
            # picture-less sibling in the same edition is not missed;
            # the backfill itself decides what changes.
            if entity.get("expires_at") is not None:
                continue
            block = next((b for b in entity.get("blocks") or []
                          if isinstance(b, dict)
                          and b.get("kind") == "publisher_article"), None)
            if block is None:
                continue
        topic = next((t for t, (_e, name, _a)
                      in publisher_feeds.CHANNELS.items()
                      if name == block.get("title")), None)
        if topic and topic not in topics:
            topics.append(topic)
    result = {"topics": topics}
    if not topics:
        result.update(hero=[], aged=[], no_image=[], applied=False)
        return result
    with store.host_operation(store.worker_scope()) as db:
        publisher_feeds.check_grant(db, store.current_scope(db), grant,
                                    gen._context(
                                        db, store.current_scope(db))[1])
    images, failures = publisher_feeds.hero_images(
        topics, load=load or publisher_feeds.fetch)
    result["feed_failures"] = failures
    result["destinations_seen"] = len(images)
    if not dry_run:
        result["backup"] = _backup_store(store, store_root)
    with store.host_operation(store.worker_scope()) as db:
        result.update(pub.backfill_hero_images(
            db, store.current_scope(db), images, dry_run=dry_run))
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True)
    action = parser.add_subparsers(dest="action", required=True)
    action.add_parser("grant", help="create explicit local Feed connector grants for this manifest")
    preview = action.add_parser("shadow", help="run one unpublished connector-only edition")
    preview.add_argument("--program", required=True)
    preview.add_argument("--scratch", type=Path, required=True)
    project = action.add_parser("grant-project", help="enroll the selected project index only")
    project.add_argument("--directory", type=Path, required=True)
    action.add_parser("grant-web", help="enroll generic web-search discovery")
    language = action.add_parser("feed-language-device", help="appoint or clear the iPhone that reports Feed language")
    owner = language.add_mutually_exclusive_group(required=True)
    owner.add_argument("--enrollment-id")
    owner.add_argument("--clear", action="store_true")
    purge = action.add_parser("purge-legacy",
                              help="tombstone legacy deterministic/restatement feed posts")
    purge.add_argument("--dry-run", action="store_true",
                       help="report what would be purged, write nothing")
    heroes = action.add_parser(
        "backfill-heroes",
        help="add hero images / honest expiry to published publisher posts")
    heroes.add_argument("--dry-run", action="store_true",
                        help="report what would change, write nothing")
    learn = action.add_parser("learn-interests",
                              help="infer lasting interests from granted history, on this Mac only")
    learn.add_argument("--program", required=True)
    learn.add_argument("--seconds", type=int, default=1500)
    run = action.add_parser("scheduled", help="publish an edition using authorized sources")
    run.add_argument("--program", required=True)
    run.add_argument("--slot", required=True)
    run.add_argument("--timezone", default=regions.timezone_name())
    run.add_argument("--max-items", type=int, default=4, choices=range(1, 5))
    run.add_argument("--max-attempts", type=int, default=SCHEDULED_ATTEMPTS,
                     choices=range(1, SCHEDULED_ATTEMPTS + 1))
    args = parser.parse_args(argv)
    logging.disable(logging.CRITICAL)  # Deliberately never render provider errors/payloads.
    from hermes_cli.coco_admin import PUBLISHER_TOPICS, load_sources, write_sources
    from hermes_cli.coco_profile_service import load_selection, load_settings, open_profile, write_settings

    selection = load_selection()
    if selection is None:
        parser.error("installed Coco profile is unavailable")
    entries = configured_entries(args.config)
    with open_profile(selection, initialize=False, admin=True) as (live, _):
        if args.action == "grant":
            result = provision(live.store, entries)
        elif args.action == "purge-legacy":
            result = purge_legacy(live.store, selection.store_root,
                                  dry_run=args.dry_run)
        elif args.action == "backfill-heroes":
            result = backfill_heroes(live.store, selection.store_root,
                                     dry_run=args.dry_run)
        elif args.action == "grant-web":
            result = grant_web(live.store)
        elif args.action == "grant-project":
            result = grant_project(selection, live.store, args.directory, load_sources=load_sources,
                                   write_sources=write_sources)
        elif args.action == "feed-language-device":
            from .feed_instructions import approve_device_language_enrollment

            approve_device_language_enrollment(live.store, args.enrollment_id)
            result = {"device_language_source_appointed": not args.clear}
        elif args.action == "learn-interests":
            from . import interest_history
            result = interest_history.learn(
                live.store, registry=load_sources(selection.store_root), native_read=native_reader(),
                program=args.program, seconds=args.seconds,
                verify_isolation=lambda record: (record["provider_id"], record["model_id"])
                == ("apple-foundation", "foundation"))
        elif args.action == "scheduled":
            learn_first(live.store, load_sources(selection.store_root), load_settings(selection.store_root),
                        args.program, native_reader())
            result = scheduled(live.store, entries, args.program, args.slot, args.timezone, args.max_items,
                               registry=load_sources(selection.store_root), settings=load_settings(selection.store_root),
                               topics=PUBLISHER_TOPICS, native_read=native_reader(),
                               max_attempts=args.max_attempts)
            result["ideas"] = scheduled_ideas(live.store, args.program, args.slot,
                                              settings=load_settings(selection.store_root))
        else:
            settings = load_settings(selection.store_root)
            with tempfile.TemporaryDirectory(prefix="coco-unpaired-", dir=args.scratch) as root:
                shadow_selection = replace(selection, store_root=Path(root))
                write_settings(shadow_selection.store_root, settings)
                with open_profile(shadow_selection, initialize=True, admin=True) as (shadow, _):
                    result = trial(live.store, shadow.store, entries, args.program, native_read=native_reader())
    print(json.dumps(result, sort_keys=True), flush=True)
    if args.action == "scheduled":
        return 0 if result.get("outcome") in ("published", "replayed") else 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
