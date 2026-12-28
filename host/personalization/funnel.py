"""Per-stage yield funnel for one Feed generation run (counts only).

Zero-yield runs were silent for days because each stage's counts were
computed, then stripped by the next whitelist (connector_cli dropped
trusted_dating stats; _collect_publisher dropped queries/dating;
composition collapsed every guard reason into one integer). This
module is the single receipt shape every stage writes into and no
stage may strip: run_surface returns it, connector_cli passes it
through whole, and the scheduled JSON log line carries it.

Counts only -- never evidence text, titles, URLs, queries or owner
material. Every number is a full count of what the stage actually
saw (never a sample, never a partial log). An empty/failed run
finalizes with a loud, specific ``empty_reason`` naming the stage
that yielded zero, the code, and the counts that prove it, plus
contributing zero stages so a second silent funnel cannot hide
behind the first.
"""
import time
from collections import Counter

SCHEMA = 1

# Stage order is pipeline order; empty_reason picks the furthest
# stage that had material and yielded nothing (the actual blocker),
# and lists earlier zero stages as contributing.
STAGES = ("collection", "bucketing", "seeds", "queries", "discovery",
          "dating", "pairs", "model", "guard", "composition",
          "publication")


def _ints(mapping):
    """Counter/dict -> plain {str: int}, dropping non-count values."""
    out = {}
    for key, value in dict(mapping or {}).items():
        if type(value) is int and value:
            out[str(key)] = value
    return dict(sorted(out.items()))


def _num(value):
    return value if type(value) is int else 0


class Funnel:
    """Mutable per-run funnel; ``snapshot`` is the receipt dict."""

    def __init__(self, surface="feed"):
        self.surface = surface
        self.started = time.monotonic()
        self.timings_ms = {}
        self.collected = {"by_family": {}, "families": 0,
                          "total_fetched": 0, "total_records": 0,
                          "total_rejected": 0}
        self.recollection = {"by_kind": {}, "total_inserted": 0,
                             "total_revised": 0, "total_unchanged": 0,
                             "total_rejected": 0, "total_withdrawn": 0}
        self.bucketed = {"available": 0, "selected": 0,
                         "available_by_purpose": {},
                         "selected_by_purpose": {},
                         "available_by_family": {},
                         "selected_by_family": {}, "withheld": {}}
        self.seeds = {"seed_records": 0, "by_category": {},
                      "signals": 0, "derived_entity_signals": 0,
                      "seed_queries": 0}
        self.queries = {"issued": 0, "seed_queries": 0,
                        "web": 0, "publisher": 0}
        self.discovery = {"web": None, "publisher": None,
                          "candidates": 0, "rejected_by_reason": {}}
        self.dating = {"attempted": 0, "dated": 0, "undated": 0}
        self.pairs = {"bundles": 0, "bundle_pairs": 0,
                      "model_join_items": 0, "seed_join_items": 0}
        self.model = {"attempts": 0, "items_per_attempt": [],
                      "items_returned": 0, "empty_attempts": 0,
                      "malformed_attempts": 0, "repair_attempts": 0,
                      "failures_by_reason": {}}
        self.guard_attempts = {"rejected_by_reason": {},
                               "rejected_total": 0, "attempts": 0}
        self.guard = {"rejected_by_reason": {}, "rejected_total": 0,
                      "accepted_local": 0, "articles": 0,
                      "backfills": 0, "candidates": 0, "ranked": 0}
        self.accepted = 0
        self.published = 0
        self.partial = False
        self.partial_reasons = []
        self.deadline = {"model_budget_s": None, "model_elapsed_ms": None,
                         "remaining_ms": None, "exceeded": False,
                         "stage_at_deadline": None}
        self._stage_started = {}

    # -- timing ------------------------------------------------------
    def stage_begin(self, stage):
        self._stage_started[stage] = time.monotonic()

    def stage_end(self, stage):
        started = self._stage_started.pop(stage, None)
        if started is not None:
            self.timings_ms[stage] = int(
                (time.monotonic() - started) * 1000)

    def timed(self, stage, fn):
        self.stage_begin(stage)
        try:
            return fn()
        finally:
            self.stage_end(stage)

    # -- stage recorders (counts only, full counts) ------------------
    def record_collectors(self, summaries):
        by_family = {}
        for row in summaries or ():
            if type(row) is not dict:
                continue
            family = str(row.get("kind") or "unknown")
            entry = by_family.setdefault(family, {
                "status": str(row.get("status") or "unknown"),
                "fetched": 0, "records": 0, "rejected": 0,
                "resolved": 0})
            for key in ("fetched", "records", "rejected", "resolved"):
                entry[key] += _num(row.get(key))
            if entry["status"] == "unavailable" or \
                    row.get("status") == "unavailable":
                entry["status"] = "unavailable"
        self.collected = {
            "by_family": dict(sorted(by_family.items())),
            "families": len(by_family),
            "total_fetched": sum(e["fetched"] for e in by_family.values()),
            "total_records": sum(e["records"] for e in by_family.values()),
            "total_rejected": sum(e["rejected"]
                                   for e in by_family.values())}

    def record_recollection(self, summaries):
        by_kind, totals = {}, Counter()
        for row in summaries or ():
            if type(row) is not dict:
                continue
            kind = str(row.get("kind") or "unknown")
            entry = by_kind.setdefault(kind, {
                "status": str(row.get("status") or "unknown")})
            for key in ("inserted", "revised", "unchanged",
                        "rejected", "withdrawn", "withheld"):
                entry[key] = entry.get(key, 0) + _num(row.get(key))
                totals[key] += _num(row.get(key))
        self.recollection = {
            "by_kind": dict(sorted(by_kind.items())),
            **{"total_" + key: totals[key] for key in
               ("inserted", "revised", "unchanged", "rejected",
                "withdrawn")}}

    def record_bucketed(self, stats, evidence=()):
        stats = stats or {}
        selected = list(evidence or ())
        self.bucketed = {
            "available": _num(stats.get("available")),
            "selected": _num(stats.get("selected")) or len(selected),
            "available_by_purpose": _ints(
                stats.get("available_by_purpose")),
            "selected_by_purpose": _ints(
                stats.get("selected_by_purpose")) or _ints(Counter(
                    "external" if e.get("web") else "local"
                    for e in selected)),
            "available_by_family": _ints(
                stats.get("available_by_family")),
            "selected_by_family": _ints(
                stats.get("selected_by_family")) or _ints(Counter(
                    str(e.get("category") or "other") for e in selected)),
            "withheld": _ints(stats.get("withheld"))}

    def record_seeds(self, *, seed_records=0, by_category=None,
                     signals=0, derived=0):
        self.seeds.update(seed_records=seed_records,
                          by_category=_ints(by_category),
                          signals=signals,
                          derived_entity_signals=derived)

    def record_discovery(self, channel, summary):
        """channel: 'web' | 'publisher'. summary: stage counts dict."""
        if type(summary) is not dict:
            summary = {"mode": "unavailable", "candidates": 0}
        dating = summary.get("trusted_dating") or {}
        entry = {
            "mode": str(summary.get("mode") or "unknown"),
            "queries": _num(summary.get("queries")),
            "seed_queries": _num(summary.get("seed_queries")),
            "candidates": _num(summary.get("candidates")),
            "backfill_candidates": _num(
                summary.get("backfill_candidates")),
            "unavailable_sources": _num(
                summary.get("unavailable_sources")),
            "rejected_by_reason": _ints(summary.get("rejected")),
            "trusted_dating": {
                "attempted": _num(dating.get("attempted")),
                "dated": _num(dating.get("dated")),
                "undated": _num(dating.get("undated"))}}
        self.discovery[channel] = entry
        self.queries[channel] = entry["queries"]
        self.queries["seed_queries"] += entry["seed_queries"]
        self.seeds["seed_queries"] += entry["seed_queries"]
        self.queries["issued"] = self.queries["web"] + \
            self.queries["publisher"]
        self.discovery["candidates"] = sum(
            (self.discovery[c] or {}).get("candidates", 0)
            for c in ("web", "publisher"))
        rejected = Counter()
        for c in ("web", "publisher"):
            rejected.update(
                (self.discovery[c] or {}).get("rejected_by_reason") or {})
        self.discovery["rejected_by_reason"] = _ints(rejected)
        self.dating = {
            key: sum(((self.discovery[c] or {}).get("trusted_dating")
                      or {}).get(key, 0) for c in ("web", "publisher"))
            for key in ("attempted", "dated", "undated")}

    def record_pairs(self, *, bundles=0, bundle_pairs=0,
                     model_join_items=0, seed_join_items=0):
        self.pairs = {"bundles": bundles, "bundle_pairs": bundle_pairs,
                      "model_join_items": model_join_items,
                      "seed_join_items": seed_join_items}

    def record_model_attempt(self, *, items=None, failure=None,
                             malformed=False, repair=False):
        self.model["attempts"] += 1
        if repair:
            self.model["repair_attempts"] += 1
        if failure:
            reasons = self.model["failures_by_reason"]
            reasons[str(failure)] = reasons.get(str(failure), 0) + 1
        if malformed:
            self.model["malformed_attempts"] += 1
        if items is not None:
            self.model["items_per_attempt"].append(items)
            self.model["items_returned"] += items
            if items == 0:
                self.model["empty_attempts"] += 1

    def record_guard(self, stats):
        stats = stats or {}
        reasons = _ints(stats.get("rejected_by_reason"))
        self.guard = {
            "rejected_by_reason": reasons,
            "rejected_total": sum(reasons.values()),
            "accepted_local": _num(stats.get("accepted_local")),
            "articles": _num(stats.get("articles")),
            "backfills": _num(stats.get("backfills")),
            "candidates": _num(stats.get("candidates")),
            "ranked": _num(stats.get("ranked"))}

    def record_guard_attempt(self, stats):
        """Guard verdict on one model attempt (repair loop).

        Composition only sees the final payload; without this the
        rejections that triggered repair vanish from the receipt.
        """
        stats = stats or {}
        reasons = Counter(self.guard_attempts["rejected_by_reason"])
        reasons.update(_ints(stats.get("rejected_by_reason")))
        self.guard_attempts = {
            "rejected_by_reason": _ints(reasons),
            "rejected_total": sum(reasons.values()),
            "attempts": self.guard_attempts["attempts"] + 1}

    def mark_partial(self, reason):
        if reason and reason not in self.partial_reasons:
            self.partial_reasons.append(str(reason))
        self.partial = bool(self.partial_reasons)

    # -- receipt -----------------------------------------------------
    def _empty_reason(self, outcome, reason):
        """Loud, specific zero-yield diagnosis. None when published."""
        if outcome == "published" and self.published:
            return None
        counts = {
            "collected_records": self.collected["total_records"],
            "bucketed_available": self.bucketed["available"],
            "bucketed_selected": self.bucketed["selected"],
            "seed_records": self.seeds["seed_records"],
            "queries_issued": self.queries["issued"],
            "discovery_candidates": self.discovery["candidates"],
            "discovery_rejected": self.discovery["rejected_by_reason"],
            "dating": dict(self.dating),
            "pairs_bundle": self.pairs["bundle_pairs"],
            "model_attempts": self.model["attempts"],
            "model_items_returned": self.model["items_returned"],
            "guard_rejected": self.guard["rejected_by_reason"],
            "guard_attempt_rejected":
                self.guard_attempts["rejected_by_reason"],
            "accepted": self.accepted, "published": self.published}
        contributing = []
        if self.queries["issued"] and not self.discovery["candidates"]:
            contributing.append("discovery_zero_candidates")
        if self.dating["attempted"] and not self.dating["dated"]:
            contributing.append("dating_all_undated")
        if self.seeds["seed_records"] and not self.pairs["bundle_pairs"] \
                and not self.pairs["seed_join_items"]:
            contributing.append("no_join_pairs_formed")
        # Furthest stage that had material and yielded nothing wins.
        if outcome in ("replayed", "busy", "unavailable"):
            stage, code = "publication", reason or outcome
        elif self.model["failures_by_reason"] and \
                not self.model["items_returned"]:
            stage = "model"
            code = next(iter(self.model["failures_by_reason"]))
        elif (self.guard["rejected_total"]
              or self.guard_attempts["rejected_total"]) \
                and not self.accepted:
            stage, code = "guard", "all_candidates_rejected"
        elif self.model["attempts"] and not self.model["items_returned"]:
            stage, code = "model", "empty_output"
        elif self.bucketed["selected"] and not self.seeds["seed_records"] \
                and not self.discovery["candidates"]:
            stage, code = "seeds", "no_seed_records"
        elif self.bucketed["available"] and not self.bucketed["selected"]:
            stage, code = "bucketing", "nothing_selected"
        elif not self.bucketed["available"] and \
                not self.collected["total_records"]:
            stage, code = "collection", reason or "no_evidence"
        elif self.queries["issued"] and not self.discovery["candidates"]:
            stage, code = "discovery", "zero_candidates"
        else:
            stage, code = "composition", reason or "no_output"
        top = ""
        if self.guard["rejected_by_reason"]:
            name, n = max(self.guard["rejected_by_reason"].items(),
                          key=lambda kv: kv[1])
            top = "; top guard rejection %s=%d" % (name, n)
        if self.discovery["rejected_by_reason"]:
            name, n = max(self.discovery["rejected_by_reason"].items(),
                          key=lambda kv: kv[1])
            top += "; top discovery rejection %s=%d" % (name, n)
        detail = (
            "EMPTY at %s (%s): collected=%d bucketed=%d/%d seeds=%d "
            "queries=%d discovery_candidates=%d dating=%d/%d/%d "
            "bundle_pairs=%d model_attempts=%d model_items=%d "
            "guard_rejected=%d accepted=%d published=%d%s" % (
                stage, code, counts["collected_records"],
                counts["bucketed_selected"], counts["bucketed_available"],
                counts["seed_records"], counts["queries_issued"],
                counts["discovery_candidates"], self.dating["attempted"],
                self.dating["dated"], self.dating["undated"],
                counts["pairs_bundle"], counts["model_attempts"],
                counts["model_items_returned"],
                sum(self.guard["rejected_by_reason"].values()),
                self.accepted, self.published, top))
        return {"stage": stage, "code": str(code), "detail": detail,
                "counts": counts, "contributing": contributing}

    def snapshot(self, outcome=None, reason=None):
        self.timings_ms["total"] = int(
            (time.monotonic() - self.started) * 1000)
        return {
            "schema": SCHEMA, "surface": self.surface,
            "outcome": outcome, "reason": reason,
            "collected": self.collected,
            "recollection": self.recollection,
            "bucketed": self.bucketed, "seeds": self.seeds,
            "queries": self.queries, "discovery": self.discovery,
            "dating": self.dating, "pairs": self.pairs,
            "model": self.model, "guard": self.guard,
            "guard_attempts": self.guard_attempts,
            "accepted": self.accepted, "published": self.published,
            "partial": bool(self.partial and self.published),
            "partial_reasons": list(self.partial_reasons),
            "deadline": dict(self.deadline),
            "timings_ms": dict(sorted(self.timings_ms.items())),
            "empty_reason": self._empty_reason(outcome, reason)}


def empty_snapshot(outcome, reason, surface="feed"):
    """Funnel skeleton for runs that never reach generation."""
    return Funnel(surface).snapshot(outcome, reason)

def _merge_counts(a, b):
    out = Counter(_ints(a))
    out.update(_ints(b))
    return _ints(out)


def _merge_entry(a, b):
    """Merge two discovery channel entries (either may be None)."""
    if not a:
        return b
    if not b:
        return a
    merged = dict(b)
    for key in ("queries", "seed_queries", "candidates",
                "backfill_candidates", "unavailable_sources"):
        merged[key] = _num(a.get(key)) + _num(b.get(key))
    merged["rejected_by_reason"] = _merge_counts(
        a.get("rejected_by_reason"), b.get("rejected_by_reason"))
    merged["trusted_dating"] = {
        key: _num((a.get("trusted_dating") or {}).get(key))
        + _num((b.get("trusted_dating") or {}).get(key))
        for key in ("attempted", "dated", "undated")}
    # Mode: a real discovery in either attempt is the truthful mode.
    if a.get("mode") == "discovery" or b.get("mode") == "discovery":
        merged["mode"] = "discovery"
    return merged


def merge_snapshots(first, second):
    """Merge attempt funnels into one scheduled receipt.

    A scheduled retry deliberately refetches nothing, so its own
    funnel shows zero queries/discovery; replacing attempt 1's
    receipt with the retry's erased exactly the stage counts that
    diagnose zero yield. Counts sum across attempts; outcome,
    reason, accepted/published and empty_reason come from the
    final attempt (recomputed detail would lie about which attempt
    published), with attempt-1 discovery preserved in the sums.
    """
    if not first:
        return second
    if not second:
        return first
    merged = dict(second)
    for section in ("collected", "recollection"):
        a, b = first.get(section) or {}, second.get(section) or {}
        entry = dict(b)
        for key, value in a.items():
            if type(value) is int:
                entry[key] = value + _num(b.get(key))
        merged[section] = entry
    merged["queries"] = {
        key: _num((first.get("queries") or {}).get(key))
        + _num((second.get("queries") or {}).get(key))
        for key in ("issued", "seed_queries", "web", "publisher")}
    discovery = {}
    for channel in ("web", "publisher"):
        discovery[channel] = _merge_entry(
            (first.get("discovery") or {}).get(channel),
            (second.get("discovery") or {}).get(channel))
    discovery["candidates"] = sum(
        (discovery[c] or {}).get("candidates", 0)
        for c in ("web", "publisher"))
    rejected = Counter()
    for channel in ("web", "publisher"):
        rejected.update((discovery[channel] or {}).get(
            "rejected_by_reason") or {})
    discovery["rejected_by_reason"] = _ints(rejected)
    merged["discovery"] = discovery
    merged["dating"] = {
        key: _num((first.get("dating") or {}).get(key))
        + _num((second.get("dating") or {}).get(key))
        for key in ("attempted", "dated", "undated")}
    model = dict(second.get("model") or {})
    first_model = first.get("model") or {}
    for key in ("attempts", "items_returned", "empty_attempts",
                "malformed_attempts", "repair_attempts"):
        model[key] = _num(first_model.get(key)) + _num(model.get(key))
    model["items_per_attempt"] = list(
        first_model.get("items_per_attempt") or ()) + list(
        model.get("items_per_attempt") or ())
    model["failures_by_reason"] = _merge_counts(
        first_model.get("failures_by_reason"),
        model.get("failures_by_reason"))
    merged["model"] = model
    for section in ("guard", "guard_attempts"):
        a, b = first.get(section) or {}, second.get(section) or {}
        entry = dict(b)
        entry["rejected_by_reason"] = _merge_counts(
            a.get("rejected_by_reason"), b.get("rejected_by_reason"))
        entry["rejected_total"] = sum(
            entry["rejected_by_reason"].values())
        for key in ("attempts",):
            if key in a or key in b:
                entry[key] = _num(a.get(key)) + _num(b.get(key))
        merged[section] = entry
    timings = dict(first.get("timings_ms") or {})
    for key, value in (second.get("timings_ms") or {}).items():
        timings[key] = _num(timings.get(key)) + _num(value)
    merged["timings_ms"] = dict(sorted(timings.items()))
    merged["partial_reasons"] = list(dict.fromkeys(
        list(first.get("partial_reasons") or ())
        + list(second.get("partial_reasons") or ())))
    merged["partial"] = bool(second.get("partial")
                             or (merged["partial_reasons"]
                                 and second.get("published")))
    merged["attempts_merged"] = _num(first.get("attempts_merged")) + 1 \
        if first.get("attempts_merged") else 2
    empty = merged.get("empty_reason")
    if isinstance(empty, dict) and isinstance(empty.get("counts"), dict):
        # The diagnosis stays the final attempt's, but its counts
        # must not claim zero queries/discovery the merged receipt
        # proves ran in attempt 1.
        counts = dict(empty["counts"])
        counts["queries_issued"] = merged["queries"]["issued"]
        counts["discovery_candidates"] = discovery["candidates"]
        counts["discovery_rejected"] = discovery["rejected_by_reason"]
        counts["dating"] = dict(merged["dating"])
        counts["model_attempts"] = model["attempts"]
        counts["model_items_returned"] = model["items_returned"]
        merged["empty_reason"] = dict(empty, counts=counts)
    return merged
