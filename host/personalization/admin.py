"""Generic local-admin surface for Feed sources (repo side of coco_admin).

The installed host's ``coco_admin`` binary/script is pinned outside
this repo; this module is the generic logic it should call, so no
owner, account or topic literal ever lives in admin code:

- ``grant-source`` / ``collect`` command specs for every root kind
  (memory, document, web, and the MCP families mail, calendar,
  reminders, messages, contacts, notes, home, projects, health),
  parameterised by kind + provider only;
- collector host-config validation (provider/kind/tool bindings,
  read-only tools only -- write tools rejected by construction);
- ``describe_sources``: granted vs configured-but-ungranted, with the
  exact grant command for each ungranted family;
- ``status_payload``: JSON-safe status rendering that cannot crash on
  bytes values (the pinned coco_admin status crash: a bytes field
  reaching json.dumps / str formatting). Bytes decode as UTF-8 with
  replacement; nested dicts/lists/tuples are walked.

Nothing here creates a grant by itself: grant creation stays
ScopeStore.grant_verified + root binding, behind the host admin's
local proof. This module only describes and validates.
"""
import json

from personalization import mcp_collectors

from . import generation as gen
from . import publication as pub


_COVERAGE_WINDOW_MS = 7 * 86400000
_MAX_POSTS_SCANNED = 1000


def feed_coverage(db, scope, *, configured=(), package_revision=None):
    """Local-admin report for the exact current scope. No collection or generation.

    Pass the installed package revision from trusted deployment metadata, if
    known. Runtime provider/model are registration labels, not account IDs.
    Existing posts have no strategy ledger: publisher posts are identifiable
    from their typed link block; other historical posts cannot be attributed.
    """
    scope, now = gen._context(db, scope)
    epoch = scope["authorization_epoch"]
    sources = {kind: dict(configured_collectors=0, bound_grants=0,
                          collected_records=0, timestamped_records=0,
                          last_accepted_observation_ms=None, last_successful_collection_ms=None,
                          selected_latest_run=0, used_current_posts=0)
               for kind in ROOT_KINDS}
    for kind in {entry["kind"] for entry in configured} & sources.keys():
        sources[kind]["configured_collectors"] = sum(entry["kind"] == kind for entry in configured)
    grants, unbound = {}, 0
    for grant_id, revision, kind in db.execute("""
        SELECT g.id,g.revision,r.kind FROM source_grants g
        LEFT JOIN evidence_roots r ON r.root_binding_id=g.root_binding_id
          AND r.grant_id=g.id AND r.grant_revision=g.revision
        WHERE g.state='active' AND g.authorization_epoch=?
          AND (g.expires_ms IS NULL OR g.expires_ms>?)""", (epoch, now)):
        if kind in sources:
            grants[(grant_id, revision)] = kind
            row = sources[kind]
            row["bound_grants"] = (row["bound_grants"] or 0) + 1
        else:
            unbound += 1

    def newest(row, field, value):
        row[field] = max(row[field] or 0, value)

    for grant_id, revision, count, dated, last in db.execute("""SELECT grant_id,
        grant_revision,COUNT(*),COUNT(source_time),MAX(observed_ms) FROM evidence_records
        WHERE state='current' AND category<>'interest' AND authorization_epoch=?
        GROUP BY grant_id,grant_revision""", (epoch,)):
        if (kind := grants.get((grant_id, revision))) is not None:
            row = sources[kind]
            row["collected_records"] += count
            row["timestamped_records"] += dated
            newest(row, "last_accepted_observation_ms", last)
    if gen._has(db, "collection_success"):
        for grant_id, revision, last in db.execute("SELECT grant_id,grant_revision,observed_ms FROM collection_success"):
            if (kind := grants.get((grant_id, revision))) is not None:
                newest(sources[kind], "last_successful_collection_ms", last)

    run = db.execute("""SELECT id,state,started_ms,completed_ms FROM generation_runs
        WHERE surface='feed' AND authorization_epoch=? ORDER BY started_ms DESC,rowid DESC LIMIT 1""",
        (epoch,)).fetchone()
    if run:
        for grant_id, revision, count in db.execute("""SELECT grant_id,grant_revision,COUNT(*)
            FROM generation_run_evidence WHERE run_id=? GROUP BY grant_id,grant_revision""", (run[0],)):
            if (kind := grants.get((grant_id, revision))) is not None:
                sources[kind]["selected_latest_run"] += count

    known_strategies = pub._has_table(db, "feed_post_strategy")
    join = ("LEFT JOIN feed_post_strategy s ON s.entity_kind=a.entity_kind AND s.id=a.id AND s.revision=a.revision"
            if known_strategies else "")
    strategy_column = "s.strategy" if known_strategies else "NULL"
    posts = db.execute(f"""SELECT r.payload,{strategy_column} FROM publication_artifacts a
        JOIN publication_revisions r ON r.entity_kind=a.entity_kind AND r.id=a.id AND r.revision=a.revision
        {join} WHERE a.entity_kind='feed_post' ORDER BY a.sequence DESC LIMIT ?""", (_MAX_POSTS_SCANNED + 1,)).fetchall()
    titles, post_keys, refs_per_post, strategies = set(), set(), {}, {}
    for payload, recorded_strategy in posts[:_MAX_POSTS_SCANNED]:
        post = json.loads(payload)
        if not pub._entitled(db, scope, "feed_post", post, now):
            continue
        titles.add(post["title"])
        post_keys.add((post["id"], post["revision"]))
        refs = post["sources"]
        refs_per_post[len(refs)] = refs_per_post.get(len(refs), 0) + 1
        has_publisher_block = any(block["kind"] == "publisher_article" for block in post.get("blocks", ()))
        strategy = recorded_strategy or ("publisher" if has_publisher_block else "unattributed")
        strategies[strategy] = strategies.get(strategy, 0) + 1
        kinds = {grants.get((ref["grant_id"], ref["grant_revision"])) for ref in refs}
        for kind in kinds:
            if kind is not None:
                row = sources[kind]
                row["used_current_posts"] = (row["used_current_posts"] or 0) + 1

    feedback = 0
    if pub._has_table(db, "feedback_state"):
        for key in db.execute("""SELECT artifact_id,artifact_revision FROM feedback_state
            WHERE artifact_kind='feed_post' AND authorization_epoch=?""", (epoch,)):
            feedback += tuple(key) in post_keys
    since = now - _COVERAGE_WINDOW_MS
    jobs = dict(db.execute("""SELECT state,COUNT(*) FROM generation_jobs
        WHERE surface='feed' AND authorization_epoch=? AND updated_ms>=? GROUP BY state""", (epoch, since)))
    runs = dict(db.execute("""SELECT state,COUNT(*) FROM generation_runs
        WHERE surface='feed' AND authorization_epoch=? AND started_ms>=? GROUP BY state""", (epoch, since)))
    runtime = db.execute("SELECT provider_id,model_id FROM generation_runtimes WHERE state='active'").fetchone()
    return dict(sources=sources, active_grants=len(grants) + unbound, unbound_grants=unbound,
                latest_run=dict(state=run[1], started_ms=run[2], completed_ms=run[3]) if run else None,
                publication=dict(posts=len(post_keys), distinct_headlines=len(titles),
                                 references_per_post=refs_per_post, strategies=strategies,
                                 sample_truncated=len(posts) > _MAX_POSTS_SCANNED),
                feedback=dict(posts_with_state=feedback),
                generation=dict(window_start_ms=since, jobs=jobs, runs=runs),
                package_revision=package_revision,
                runtime=dict(provider=runtime[0], model=runtime[1]) if runtime else None)

ROOT_KINDS = gen.ROOT_KINDS
MCP_KINDS = mcp_collectors.ROOT_KINDS

# Default adapter per kind, as data. Providers are host-config values,
# never owner data: the same table serves any installation.
ADAPTERS = dict(
    memory="local-files", document="local-files", web="web-discovery",
    conversations=mcp_collectors.CONVERSATION_ADAPTER,
    **{kind: mcp_collectors.ADAPTER_ID for kind in MCP_KINDS})
DEFAULT_PROVIDERS = dict(
    memory="local-memory", document="local-documents",
    web="publisher-feeds", conversations="local-sessions",
    mail=mcp_collectors.PERSONAL_PROVIDER, calendar=mcp_collectors.PERSONAL_PROVIDER, reminders=mcp_collectors.PERSONAL_PROVIDER,
    messages=mcp_collectors.PERSONAL_PROVIDER, contacts=mcp_collectors.PERSONAL_PROVIDER, notes=mcp_collectors.PERSONAL_PROVIDER,
    home="home-assistant-mcp", projects="projects-mcp",
    health="health-export")


def grant_source_spec(kind, provider=None):
    """Validated grant-source parameters for one kind/provider."""
    if kind not in ROOT_KINDS:
        raise ValueError("unknown kind: %r" % (kind,))
    provider = provider or DEFAULT_PROVIDERS[kind]
    if kind in MCP_KINDS:
        # A grant for a family with no read-only tool bound is useless
        # and misleading; fail at admin time, not collection time.
        mcp_collectors.resolve_binding(provider, kind)
    return dict(kind=kind, provider=provider, adapter=ADAPTERS[kind],
                operations=["read", "index", "synthesize"]
                + (["discover"] if kind == "web" else []),
                sensitivity="ordinary" if kind == "web" else "personal",
                command=mcp_collectors.grant_command(kind, provider))


def collect_spec(kind, provider=None):
    if kind not in ROOT_KINDS:
        raise ValueError("unknown kind: %r" % (kind,))
    provider = provider or DEFAULT_PROVIDERS[kind]
    return dict(kind=kind, provider=provider,
                command=mcp_collectors.collect_command(kind, provider))


def validate_collector_config(config):
    """Validate host collector config; return normalised entries.

    Config shape (host file, owner-chosen providers only):
      {"collectors": [{"kind": "mail", "provider": "personal-ro",
                       "tool": "mail_search", "limit": 20}, ...],
       "publisher_topics": ["<explicit subscription>", ...]}  # optional
    ``tool`` overrides the logical default with the installed server's
    real read-tool name and must pass read-only validation. Unknown
    kinds, duplicate kind/provider pairs, write tools and unbounded
    limits are rejected. No topic default exists here: publisher
    topics are either an explicit subscription (stored against the
    grant) or signal-selected at collection time.
    """
    if type(config) is not dict or set(config) - {"collectors",
                                                 "publisher_topics"}:
        raise ValueError("invalid collector config")
    entries, seen = [], set()
    for raw in config.get("collectors") or ():
        if type(raw) is not dict or set(raw) - {"kind", "provider",
                                                "tool", "limit"}:
            raise ValueError("invalid collector entry")
        kind = raw.get("kind")
        provider = raw.get("provider") or DEFAULT_PROVIDERS.get(kind)
        if kind not in MCP_KINDS or not provider:
            raise ValueError("invalid collector kind/provider")
        if (kind, provider) in seen:
            raise ValueError("duplicate collector %s/%s" % (kind, provider))
        seen.add((kind, provider))
        binding = None
        if raw.get("tool"):
            if not mcp_collectors.validate_read_tool(raw["tool"]):
                raise ValueError("tool is not read-only: %s" % raw["tool"])
            binding = {provider: {kind: raw["tool"]}}
        tool = mcp_collectors.resolve_binding(provider, kind, binding)
        limit = raw.get("limit", mcp_collectors.DEFAULT_LIMIT)
        if type(limit) is not int or not 1 <= limit <= \
                mcp_collectors.MAX_RECORDS_PER_FETCH:
            raise ValueError("collector limit out of bounds")
        entries.append(dict(kind=kind, provider=provider, tool=tool,
                            binding=binding, limit=limit))
    topics = config.get("publisher_topics")
    if topics is not None and (type(topics) not in (list, tuple)
                               or len(topics) > 14
                               or not all(type(t) is str and t
                                          for t in topics)):
        raise ValueError("invalid publisher_topics subscription")
    return dict(collectors=entries,
                publisher_topics=tuple(topics) if topics else None)


def describe_sources(granted, configured):
    """Granted vs ungranted report with exact grant commands.

    ``granted`` is generation.list_granted_sources output;
    ``configured`` is validate_collector_config(...)["collectors"]
    (or any kind/provider dicts). A configured family with no live
    grant bound to its root kind is ungranted: it must never be
    fetched, and the report carries the command that grants it.
    """
    bound = {(g.get("root_kind"), g.get("provider_id"))
             for g in granted or () if g.get("root_kind")}
    report = []
    for entry in configured or ():
        kind, provider = entry["kind"], entry["provider"]
        is_granted = (kind, provider) in bound
        row = dict(kind=kind, provider=provider, granted=is_granted)
        if not is_granted:
            row["grant_command"] = mcp_collectors.grant_command(
                kind, provider)
        report.append(row)
    return report


def build_collectors(granted, configured, *, transport, live_grant,
                     native_kinds=()):
    """Build collector descriptors for collect_collectors.

    ``granted`` is list_granted_sources output; ``configured`` is
    validate_collector_config(...)["collectors"]. A configured family
    with no live grant bound to its root kind is ungranted: its
    descriptor carries grant=None and its transport is never called.
    Never treats configured account access as an implicit feed source
    grant. Native dispatch is a separate host opt-in per family.
    """
    bound = {(g.get("root_kind"), g.get("provider_id")): g
             for g in granted or () if g.get("root_kind")}
    descriptors = []
    for entry in configured or ():
        kind, provider = entry["kind"], entry["provider"]
        grant = bound.get((kind, provider))
        if grant is None:
            descriptors.append(dict(grant=None, kind=kind, provider=provider))
        else:
            descriptors.append(dict(
                grant=live_grant(grant["grant_id"]), kind=kind,
                provider=provider, transport=transport,
                binding=entry.get("binding"),
                limit=entry.get("limit", mcp_collectors.DEFAULT_LIMIT)))
            if kind in native_kinds:
                descriptors[-1]["native_dispatch"] = True
    return descriptors


def status_payload(value):
    """JSON-safe copy of a status value; bytes can never crash it.

    The pinned coco_admin status path crashed when a bytes value
    (e.g. a subprocess/program digest field) reached json.dumps.
    Here bytes decode UTF-8/replace, tuples become lists, dict keys
    stringify, and anything else non-JSON becomes its bounded repr.
    """
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    if isinstance(value, dict):
        return {str(k): status_payload(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [status_payload(v) for v in value]
    if value is None or type(value) in (str, int, float, bool):
        return value
    return repr(value)[:200]


def status_json(value):
    """Status as JSON text; the bytes-crash fix in one call."""
    return json.dumps(status_payload(value), ensure_ascii=False,
                      sort_keys=True)
