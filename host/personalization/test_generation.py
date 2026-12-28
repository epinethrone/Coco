"""Grant-scoped evidence, job ledger, local runtime and publish orchestration.

Disposable private ScopeStore, disposable synthetic notes in a temporary
root and a disposable local fixture "model" program executed as a real child
process (under sandbox-exec on macOS). Fictional IDs only; the fixture is a
deterministic test program, NOT real model inference, and verify_isolation /
verify_local / admin_allowed are synthetic test callbacks, not installed
attestation, local-admin proof or G2/G4 acceptance. No live data, network,
paid provider or settings are touched.
"""
from pathlib import Path
import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from jsonschema import Draft202012Validator, FormatChecker

from host.personalization import admin
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import generation_runtime as rt
from host.personalization import publication as pub
from host.personalization.coco_worker import ScopeIdentity, ScopeStore, Denied, key_bytes

SCHEMA = json.loads((Path(__file__).resolve().parents[2] /
                     "contracts/personalization/v1/schema.json").read_text())
VALIDATOR = Draft202012Validator(SCHEMA, format_checker=FormatChecker())
# The installed interpreter is admin group-writable, which program_digest
# rightly refuses; tests run a private 0700 copy of the launcher binary.
SYSTEM_PYTHON = os.path.realpath(sys.executable)
PYTHON = None
SANDBOX = sys.platform == "darwin" and os.path.exists(rt.SANDBOX_EXEC)

# Fixture local program: derives items from the supplied evidence text.
FIXTURE = r'''
import json, sys
req = json.loads(sys.stdin.buffer.read().decode("utf-8"))
MODE = %(mode)r
ev = req.get("evidence", [])
def first(text):
    line = [l.strip("# ").strip() for l in text.splitlines() if l.strip()][0]
    return line[:80]
if MODE == "sleep":
    import time; time.sleep(60)
if MODE == "flood":
    sys.stdout.write("x" * (70 * 1024)); sys.exit(0)
if MODE == "garbage":
    sys.stdout.write("not json"); sys.exit(0)
if MODE == "crash":
    sys.exit(3)
if MODE == "net":
    import socket
    s = socket.socket(); s.settimeout(2)
    try:
        s.connect(("127.0.0.1", %(port)d)); sys.exit(4)
    except OSError:
        pass
if MODE == "write":
    try:
        open("marker.txt", "w").write("x"); sys.exit(5)
    except OSError:
        pass
if MODE == "env":
    import os
    if set(os.environ) - {"PATH", "LC_ALL", "__CF_USER_TEXT_ENCODING"}:
        sys.exit(6)
if req["recipe"] == "feed":
    items = []
    for e in ev[:req["max_items"]]:
        head = first(e["text"])
        sources = [{"id": e["id"], "revision": e["revision"]}]
        if MODE == "unknown_ref":
            sources = [{"id": "fixture-unknown", "revision": "r"}]
        items.append({"semanticSubject": head, "semanticUpdate": "noted " + e["revision"][:6] if MODE == "fresh" else "noted",
                      "category": "vault", "title": "Update: " + head,
                      "bodyMarkdown": "**Summary.** " + " ".join(e["text"].split())[:200],
                      "why": "Cited from an authorized note.", "sources": sources, "previews": []})
    print(json.dumps({"items": [] if MODE == "empty" else items}))
else:
    props = []
    for e in ev[:req["max_items"]]:
        head = first(e["text"])
        props.append({"semanticSubject": head, "semanticAction": "prepare", "semanticDeliverable": "checklist",
                      "category": "Planning Work", "title": "Prepare: " + head, "summary": "Plan from the note.",
                      "detail": " ".join(e["text"].split())[:300], "suitability": "The note mentions it.",
                      "outcome": "A checklist.", "artwork": "project",
                      "sources": [{"id": e["id"], "revision": e["revision"]}],
                      "deliverables": [{"title": "Checklist", "description": "Steps from the note."}],
                      "requiredCapabilities": ["fixture-cap"] if MODE == "caps" else [],
                      "requiredConnections": [], "missingInformation": []})
    print(json.dumps({"proposals": props}))
'''


class GenerationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name).resolve()
        self.root = base / "scope"
        self.root.mkdir(mode=0o700)
        self.vault = base / "vault"
        (self.vault / "notes").mkdir(parents=True, mode=0o700)
        self.vault.chmod(0o700)
        self.programs = base / "programs"
        self.programs.mkdir(mode=0o700)
        global PYTHON
        PYTHON = str(self.programs / "python")
        shutil.copyfile(SYSTEM_PYTHON, PYTHON)
        os.chmod(PYTHON, 0o700)
        # The interpreter is a relocated standalone build: a bare binary copy
        # loses its stdlib prefix (it falls back to a stale build-time path),
        # so point the private copy back at the base install's stdlib. The
        # child's empty environment and the sandbox's read-allowed profile
        # leave this file as trusted host configuration, not a data leak.
        # sys.base_prefix (not dirname(sys.executable)) keeps this working in
        # CI, where the venv python is a symlink to a normal system python.
        (self.programs / "pyvenv.cfg").write_text(
            "home = {}\ninclude-system-site-packages = false\n"
            "version = {}.{}.{}\n".format(sys.base_prefix,
                                          *sys.version_info[:3]),
            encoding="utf-8")
        self.now = 1800000000000
        self.local_calls = []
        self.identity = ScopeIdentity("fixture-install", "fixture-principal", "fixture-profile", "fixture-scope")
        self.store = ScopeStore(self.root, self.identity, Ed25519PrivateKey.generate(),
                                verify_binding=lambda *_: True, verify_local=self.verify_local,
                                invalidate=gen.invalidate, initialize=True, clock=lambda: self.now)
        self.addCleanup(self.store.close)
        with self.store.host_operation(self.store.worker_scope()) as db:
            pub.migrate(db)
            gen.migrate(db)
        self.store.enroll_verified(key_bytes(Ed25519PrivateKey.generate().public_key()),
                                   ["/v1/bootstrap", "/v1/sync"], self.now + 30 * 86400000)
        self.grant = self.new_grant("source-vault", "root-vault")
        self.write_note("n1", "# Bench order\nTwo workbenches arrive Tuesday for the workshop.")
        self.write_note("n2", "# Garden plan\nPlant tomatoes after the last frost in May.")
        self.files = {"n1": "notes/n1.md", "n2": "notes/n2.md"}
        self.bound = pipe.bind_root(self.store, self.grant, str(self.vault), "document",
                                    admin_allowed=lambda *_: True, verify_local=self.verify_local)
        self.script = self.program("normal")
        self.runtime = self.register(self.script)

    # --- fixtures ----------------------------------------------------------
    def verify_local(self, db, action, scope, details):
        self.assertTrue(db.in_transaction)
        self.local_calls.append(action)
        return True

    def new_grant(self, source, root, sensitivity=("ordinary", "personal"), operations=("read", "index", "synthesize")):
        return self.store.grant_verified(source_id=source, adapter_id="fixture-adapter",
            provider_id="fixture-provider", root_binding_id=root, operations=list(operations),
            allowed_sensitivity=list(sensitivity))

    def current_grant(self, gid):
        return self.store._grant_wire(self.store.db.execute(
            "SELECT * FROM source_grants WHERE id=?", (gid,)).fetchone())

    def write_note(self, name, text):
        path = self.vault / "notes" / (name + ".md")
        path.write_text(text, encoding="utf-8")
        path.chmod(0o600)

    def program(self, mode, port=0, name=None):
        path = self.programs / ((name or mode) + ".py")
        path.write_text(FIXTURE % dict(mode=mode, port=port), encoding="utf-8")
        path.chmod(0o600)
        return str(path)

    def register(self, script):
        digests = [rt.program_digest(PYTHON)[0], rt.program_digest(script)[0]]
        with self.store.host_operation(self.store.worker_scope()) as db:
            return gen.register_runtime(db, self.store.current_scope(db), provider_id="fixture-local",
                                        model_id="fixture-model", program_digests=digests,
                                        verify_local=self.verify_local)

    def collect(self, keys=("n1", "n2")):
        self.grant = self.current_grant(self.grant["id"])
        return pipe.collect_documents(self.store, self.grant, self.bound, "notes", keys,
                                      resolve_path=lambda key: self.files.get(key[1]))

    def generate(self, surface="feed", slot="slot-1", script=None, isolation=True, **kw):
        return pipe.run_surface(self.store, surface, slot, program_paths=[PYTHON, script or self.script],
                                verify_isolation=lambda runtime: isolation, sandbox=SANDBOX,
                                timezone="Europe/Amsterdam", **kw)

    def sync(self, mode="snapshot"):
        changes, base, cursor = [], 0, None
        while True:
            with self.store.host_operation(self.store.worker_scope()) as db:
                page = pub.read_sync(db, self.store.current_scope(db),
                                     dict(mode=mode, cursor=cursor, base_watermark=base, limit=50))
            VALIDATOR.validate(page)
            changes += page["data"]["changes"]
            if not page["data"]["has_more"]:
                return changes
            base, cursor = page["data"]["end_watermark"], page["data"]["cursor"]

    def status(self, surface="feed"):
        with self.store.host_operation(self.store.worker_scope()) as db:
            return gen.generation_status(db, self.store.current_scope(db), surface)

    def rows(self, sql, args=()):
        return self.store.db.execute(sql, args).fetchall()

    def test_feed_coverage_tracks_evidence_without_returning_private_rows(self):
        def coverage():
            with self.store.host_operation(self.store.worker_scope()) as db:
                return admin.feed_coverage(db, self.store.current_scope(db),
                                           configured=[dict(kind="mail", provider="personal-ro")])

        before = coverage()
        self.assertEqual(before["sources"]["document"]["bound_grants"], 1)
        self.assertEqual(before["sources"]["document"]["collected_records"], 0)
        self.assertEqual(before["sources"]["mail"]["configured_collectors"], 1)
        self.assertEqual(before["sources"]["mail"]["bound_grants"], 0)
        self.assertIsNone(before["latest_run"])
        self.assertEqual(before["publication"]["posts"], 0)

        self.assertEqual(self.collect()["inserted"], 2)
        self.assertEqual(self.generate()["outcome"], "published")
        after = coverage()
        document = after["sources"]["document"]
        self.assertEqual(document["collected_records"], 2)
        self.assertEqual(document["timestamped_records"], 2)
        self.assertEqual(document["last_accepted_observation_ms"], self.now)
        self.assertEqual(document["last_successful_collection_ms"], self.now)
        self.assertEqual(document["selected_latest_run"], 2)
        self.assertEqual(document["used_current_posts"], 2)
        self.assertEqual(after["publication"]["posts"], 2)
        self.assertEqual(after["publication"]["distinct_headlines"], 2)
        self.assertEqual(after["publication"]["references_per_post"], {1: 2})
        self.assertEqual(after["publication"]["strategies"], {"local_model": 2})
        self.assertEqual(after["latest_run"]["state"], "published")
        self.assertEqual(after["runtime"]["model"], "fixture-model")
        self.assertEqual(after["feedback"]["posts_with_state"], 0)
        encoded = admin.status_json(after)
        for private in ("Bench order", "Garden plan", "fixture-principal", str(self.root), self.grant["id"]):
            self.assertNotIn(private, encoded)

        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        revoked = coverage()
        self.assertEqual(revoked["sources"]["document"]["bound_grants"], 0)
        self.assertEqual(revoked["sources"]["document"]["collected_records"], 0)
        self.assertEqual(revoked["publication"]["posts"], 0)
        self.assertIsNone(revoked["latest_run"])
        self.assertFalse(self.rows("SELECT 1 FROM feed_post_strategy"))
        self.assertFalse(self.rows("SELECT 1 FROM collection_success"))

    # --- evidence ledger -----------------------------------------------------
    def test_collection_persists_grant_bound_evidence_without_paths(self):
        counts = self.collect()
        self.assertEqual((counts["inserted"], counts["rejected"]), (2, 0))
        rows = self.rows("SELECT * FROM evidence_records")
        self.assertEqual({r["grant_id"] for r in rows}, {self.grant["id"]})
        self.assertEqual({r["sensitivity"] for r in rows}, {"personal"})  # conservative classifier
        dump = json.dumps([dict(r) for r in rows] + [dict(r) for r in self.rows("SELECT * FROM evidence_roots")])
        self.assertNotIn(str(self.vault), dump)
        self.assertNotIn("n1.md", dump)
        self.assertIn("evidence_root", self.local_calls)
        again = self.collect()
        self.assertEqual(again["unchanged"], 2)
        self.write_note("n1", "# Bench order\nThe workbenches are delayed to Thursday.")
        revised = self.collect()
        self.assertEqual(revised["revised"], 1)

    def test_content_collection_requires_registered_root(self):
        other = self.new_grant("source-other", "root-other")
        with self.store.host_operation(self.store.worker_scope()) as db:
            self.assertTrue(gen.registry_check(db, None, other, "read", None, None))
            self.assertFalse(gen.registry_check(db, None, other, "read", ("document", "n1"), "personal"))
            self.assertFalse(gen.registry_check(db, None, dict(other, root_binding_id=None),
                                                "read", None, None))

    def test_unverifiable_record_is_withheld_and_unsafe_record_withdrawn(self):
        self.collect()
        ids = {json.loads(r["native_key"])[1]: r["id"] for r in self.rows("SELECT * FROM evidence_records")}
        del self.files["n2"]                   # selection unavailable: not proof of deletion
        self.collect()
        state = dict(self.rows("SELECT id,state FROM evidence_records"))
        self.assertEqual(state, {ids["n1"]: "current", ids["n2"]: "withheld"})
        self.assertEqual(self.generate()["outcome"], "published")
        cited = {s["record_id"] for c in self.sync() if c["entity_kind"] == "feed_post"
                 for s in c["entity"]["sources"]}
        self.assertEqual(cited, {ids["n1"]})
        self.assertEqual(self.generate("ideas", "ideas-withdraw")["outcome"], "published")
        self.files["n1"] = "notes/n1.txt"      # verified file now unsafe: keyed withdrawal
        path = self.vault / "notes" / "n1.txt"
        path.write_bytes(b"\xff\xfe not utf-8")
        path.chmod(0o600)
        counts = self.collect()
        self.assertEqual(counts["withdrawn"], 1)
        self.assertFalse(self.rows("SELECT 1 FROM publication_revisions WHERE entity_kind!='generation_status'"))
        self.assertFalse(self.rows("SELECT 1 FROM publication_artifacts"))
        self.assertEqual({r[0] for r in self.rows("SELECT entity_kind FROM publication_changes WHERE reason='deleted'")},
                         {"feed_post", "feed_edition", "idea_proposal"})
        self.assertEqual(dict(self.rows("SELECT id,state FROM evidence_records")), {ids["n2"]: "withheld"})

    def test_memory_collection_uses_occurrence_ledger(self):
        grant = self.new_grant("source-memory", "root-memory")
        home = Path(self.tmp.name).resolve() / "home"
        (home / "memories").mkdir(parents=True, mode=0o700)
        home.chmod(0o700)
        memory = home / "memories" / "USER.md"
        memory.write_text("Prefers metric units.\n§\nWorks on a cedar workbench project.\n§\n"
                          "api_key = fixture-not-a-secret-123456\n", encoding="utf-8")
        memory.chmod(0o600)
        root = pipe.bind_root(self.store, grant, str(home), "memory", admin_allowed=lambda *_: True,
                              verify_local=self.verify_local)
        grant = self.current_grant(grant["id"])
        counts = pipe.collect_memory(self.store, grant, root, "user_memory", enabled=lambda _: True)
        self.assertEqual(counts["inserted"], 2)   # credential-like entry excluded by the collector
        self.assertNotIn("api_key", json.dumps([dict(r) for r in self.rows("SELECT text FROM evidence_records")]))
        memory.write_text("Prefers metric units.\n", encoding="utf-8")
        grant = self.current_grant(grant["id"])
        counts = pipe.collect_memory(self.store, grant, root, "user_memory", enabled=lambda _: True)
        self.assertEqual((counts["withdrawn"], counts["inserted"]), (1, 0))
        self.assertEqual(self.rows("SELECT COUNT(*) FROM evidence_records WHERE source_id='source-memory'")[0][0], 1)

    def test_offline_display_only_for_ordinary_records_and_grants(self):
        grant = self.new_grant("source-ordinary", "root-ordinary", sensitivity=("ordinary",))
        base = Path(self.tmp.name).resolve() / "ordinary"
        (base / "notes").mkdir(parents=True, mode=0o700)
        base.chmod(0o700)
        (base / "notes" / "o.md").write_text("# Library hours\nThe branch opens at nine on Saturdays.")
        (base / "notes" / "o.md").chmod(0o600)
        ordinary = lambda *_: "ordinary"
        root = pipe.bind_root(self.store, grant, str(base), "document", admin_allowed=lambda *_: True,
                              verify_local=self.verify_local, classify=ordinary)
        pipe.collect_documents(self.store, self.current_grant(grant["id"]), root, "notes", ("o",),
                               resolve_path=lambda key: "notes/o.md", classify=ordinary)
        self.collect()
        self.assertEqual(self.generate()["outcome"], "published")
        offline = {p["entity"]["title"]: p["entity"]["offline_display_allowed"] for p in self.sync()
                   if p["entity_kind"] == "feed_post"}
        self.assertEqual(offline, {"Update: Library hours": True, "Update: Bench order": False,
                                   "Update: Garden plan": False})

    # --- end to end ---------------------------------------------------------
    def test_feed_end_to_end_publishes_locally_generated_edition(self):
        self.collect()
        result = self.generate()
        self.assertEqual(result["outcome"], "published", result)
        self.assertEqual(result["accepted"], 2)
        changes = [c for c in self.sync() if c["entity_kind"] != "generation_status"]
        kinds = sorted(c["entity_kind"] for c in changes)
        self.assertEqual(kinds, ["feed_edition", "feed_post", "feed_post"])
        posts = [c["entity"] for c in changes if c["entity_kind"] == "feed_post"]
        self.assertTrue(any("Tuesday" in p["body"] for p in posts), "derived from the actual note")
        edition = next(c["entity"] for c in changes if c["entity_kind"] == "feed_edition")
        self.assertEqual((edition["inference_mode"], edition["model_id"], edition["generation_run_id"]),
                         ("local", "fixture-model", result["run_id"]))
        # The edition's post_ids is the host's authoritative
        # personalized order — exactly the published post order, which the
        # phone must preserve rather than re-score.
        self.assertEqual(edition["post_ids"], [p["id"] for p in posts])
        records = {r["id"]: r for r in self.rows("SELECT * FROM evidence_records")}
        for post in posts:
            self.assertFalse(post["offline_display_allowed"])  # personal classification
            for ref in post["sources"]:
                self.assertEqual(records[ref["record_id"]]["revision"], ref["revision"])
                self.assertEqual(ref["grant_id"], self.grant["id"])
        job = self.rows("SELECT state,attempt FROM generation_jobs")[0]
        self.assertEqual(tuple(job), ("succeeded", 1))
        run = self.rows("SELECT state,output_digest FROM generation_runs")[0]
        self.assertEqual(run["state"], "published")
        self.assertEqual(len(run["output_digest"]), 64)
        status = self.status()
        self.assertEqual((status["phase"], status["output_class"]), ("ready", "personalized"))
        # Same slot and epoch: idempotent, no second run or publication.
        self.assertEqual(self.generate()["outcome"], "replayed")
        self.assertEqual(len(self.rows("SELECT * FROM generation_runs")), 1)

    def test_ideas_end_to_end_and_readiness_is_not_invented(self):
        self.collect()
        result = self.generate("ideas", "ideas-1")
        self.assertEqual(result["outcome"], "published", result)
        ideas = [c["entity"] for c in self.sync() if c["entity_kind"] == "idea_proposal"]
        self.assertEqual(len(ideas), 2)
        self.assertEqual({i["readiness"] for i in ideas}, {"ready"})
        self.assertEqual({i["category"] for i in ideas}, {"planning_work"})
        self.assertEqual({i["execution_offer"]["mode"] for i in ideas}, {"user_authored"})
        caps = self.register(self.program("caps"))
        result = self.generate("ideas", "ideas-2", script=self.program("caps"))
        self.assertEqual(result["outcome"], "published", result)
        ideas = [c["entity"] for c in self.sync() if c["entity_kind"] == "idea_proposal"]
        self.assertEqual({(i["readiness"], i["readiness_reason"]) for i in ideas},
                         {("blocked", "capability_registry_unavailable")})
        self.assertEqual({i["model_id"] for i in ideas}, {caps["model_id"]})

    def test_deadline_benchmark_uses_only_selected_current_owner_evidence(self):
        script = self.program("empty")
        self.register(script)
        self.write_note("n1", "# Workshop lease\nWorkshop lease renewal is due 2027-01-20 for $900.")
        self.write_note("n2", "# Clinic schedule\nThe night shift starts at 22:00 in Lisbon.")

        self.collect(keys=("n2",))
        self.assertEqual(self.generate(slot="other-owner", script=script)["outcome"], "empty")
        self.assertFalse(any(c["entity_kind"] == "feed_post" for c in self.sync()))

        self.collect()
        # Seed semantics: a deadline in the owner's own notes is a seed
        # for discovery/synthesis, not a post. With an empty model and
        # no external development joined to it, the edition is
        # truthfully empty instead of handing the entry back.
        self.assertEqual(self.generate(slot="actionable", script=script)["outcome"], "empty")
        posts = [c["entity"] for c in self.sync() if c["entity_kind"] == "feed_post"]
        self.assertEqual(posts, [])
        with self.store.host_operation(self.store.worker_scope()) as db:
            report = admin.feed_coverage(db, self.store.current_scope(db))
        self.assertEqual(report["publication"]["strategies"], {})

        # Explicit source revocation models obsolete evidence; it does not
        # imply that today's pipeline understands natural-language resolution.
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        self.assertEqual(self.generate(slot="obsolete", script=script)["outcome"], "empty")
        self.assertFalse(any(c["entity_kind"] == "feed_post" for c in self.sync()))

    def test_second_edition_reuses_semantic_identity_and_cross_slot_repeat_is_dropped(self):
        self.collect()
        self.generate(slot="slot-1")
        first = {c["entity"]["semantic_key"]: c["entity"]["id"] for c in self.sync()
                 if c["entity_kind"] == "feed_post"}
        # A different slot repeating the same updates publishes nothing new.
        repeat = self.generate(slot="slot-2")
        self.assertEqual((repeat["outcome"], repeat["reason"]), ("empty", "no_output"))
        # Same slot again in a later epoch reuses post IDs with new revisions.
        self.new_grant("source-unrelated", None, operations=("read",))
        result = self.generate(slot="slot-1")
        self.assertEqual(result["outcome"], "published", result)
        second = {c["entity"]["semantic_key"]: c["entity"]["id"] for c in self.sync()
                  if c["entity_kind"] == "feed_post"}
        self.assertEqual(first, second)

    # --- authority fences ----------------------------------------------------
    def test_revocation_purges_evidence_tombstones_and_cancels_jobs(self):
        self.collect()
        self.generate()
        with self.store.host_operation(self.store.worker_scope()) as db:
            queued = gen.enqueue(db, self.store.current_scope(db), "ideas", "ideas-1")
        grant = self.current_grant(self.grant["id"])
        self.store.revoke_grant_verified(grant["id"], grant["revision"])
        self.assertEqual(self.rows("SELECT COUNT(*) FROM evidence_records")[0][0], 0)
        self.assertEqual(self.rows("SELECT COUNT(*) FROM evidence_roots")[0][0], 0)
        self.assertEqual(self.rows("SELECT state FROM generation_jobs WHERE id=?", (queued["id"],))[0][0],
                         "cancelled")
        self.assertEqual([c for c in self.sync() if c["entity_kind"] != "generation_status"], [])
        fences = {r[0] for r in self.rows("SELECT entity_kind FROM publication_hide_fences")}
        self.assertEqual(fences, {"feed_post", "feed_edition"})
        self.assertEqual(self.generate(slot="slot-9")["outcome"], "empty")

    def test_evidence_revision_between_lease_and_publish_fences_publication(self):
        self.collect()
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            job = gen.enqueue(db, scope, "feed", "slot-1")
            plan = gen.lease(db, scope, job["id"])
        raw = rt.run_local(plan.runtime, [PYTHON, self.script], pipe.build_request(plan),
                           verify_isolation=lambda _: True, sandbox=SANDBOX)
        self.write_note("n1", "# Bench order\nCancelled.")
        self.collect()
        # The revised/cancelled snapshot record resolves
        # at composition, so no outdated post is composed and the edition
        # is empty -- not an output_rejected failure, and nothing reaches
        # the publish fence. The lease is untouched.
        with self.store.host_operation(self.store.worker_scope()) as db:
            composition = pipe.compose_feed(db, plan, pipe.parse_output(raw), now=self.now,
                                            edition_kind="manual", timezone="UTC")
        self.assertIsNone(composition.publication)
        self.assertEqual(composition.accepted, 0)
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes")[0][0], 0)
        self.assertEqual(self.rows("SELECT state FROM generation_jobs")[0][0], "leased")

    def test_single_agenda_fact_only_occupies_one_post(self):
        from dataclasses import replace
        from unittest.mock import patch

        self.collect(("n1",))
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            job = gen.enqueue(db, scope, "feed", "agenda-dedup")
            plan = gen.lease(db, scope, job["id"])
            record, = plan.evidence
            plan = replace(plan, evidence=[dict(record, timely_agenda=True)])
            first = dict(semanticSubject="Workshop booking", semanticUpdate="starts Friday",
                         category="calendar", title="Workshop booking starts Friday",
                         bodyMarkdown="The workshop booking starts Friday.",
                         why="The workshop blocks your Friday afternoon.", previews=[],
                         sources=[dict(id=record["record_id"], revision=record["revision"])])
            second = dict(first, semanticSubject="Studio schedule", semanticUpdate="afternoon reserved",
                          title="Studio schedule: afternoon reserved",
                          bodyMarkdown="The studio is reserved Friday afternoon.")
            with patch.object(pipe, "_rank_items", side_effect=lambda candidates, *_: candidates):
                composition = pipe.compose_feed(db, plan, dict(items=[first, second]), now=self.now,
                                                edition_kind="manual", timezone="UTC")
            self.assertEqual(composition.rejected, 0)
            self.assertEqual(composition.accepted, 1)

    def test_expiry_fences_both_selection_and_publication(self):
        self.collect(("n1",))
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            row, = gen._select_evidence(db, scope, self.now)
            ref = tuple(row[key] for key in ("record_id", "revision", "source_id", "grant_id", "grant_revision"))
            expiry = self.now + 1000
            db.execute("UPDATE evidence_records SET expires_at=? WHERE id=?", (gen.stamp(expiry), ref[0]))
            self.assertTrue(gen._record_current(db, scope, ref, expiry - 1))
            self.assertFalse(gen._record_current(db, scope, ref, expiry))
            self.assertEqual(gen._select_evidence(db, scope, expiry), [])

    def test_record_resolved_by_newer_completion(self):
        # A record still current in the ledger is resolved when a
        # newer record from the same source marks completion/cancellation.
        self.collect(("n1",))
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            ref = tuple(db.execute(
                "SELECT id,revision,source_id,grant_id,grant_revision "
                "FROM evidence_records WHERE category='notes'").fetchone())
            self.assertFalse(gen._record_resolved(db, scope, ref, self.now))
        self.write_note("n3", "# Bench order\nCompleted, both workbenches arrived.")
        self.files["n3"] = "notes/n3.md"
        self.collect(("n1", "n3"))
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            self.assertTrue(gen._record_resolved(db, scope, ref, self.now))

    def test_build_request_bundles_carry_decodable_slots(self):
        # The native adapter decodes bundle slots as non-optional
        # strings (record_id/revision/text/category). Every slot must carry
        # non-null values or the adapter's JSONDecoder fails the whole run.
        self.collect()
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            plan = gen.lease(db, scope, gen.enqueue(db, scope, "feed", "slot-1")["id"])
        body = json.loads(pipe.build_request(plan).decode("utf-8"))
        self.assertIn("bundles", body)
        self.assertTrue(body["bundles"])
        seen = 0
        for bundle in body["bundles"]:
            slots = []
            if bundle["primary"] is not None:
                slots.append(bundle["primary"])
            for group in ("context", "constraint", "relationship", "resolving"):
                slots.extend(bundle[group])
            for slot in slots:
                for key in ("record_id", "revision", "text", "category"):
                    self.assertIsInstance(slot.get(key), str, (key, slot))
                    self.assertTrue(slot.get(key), (key, slot))
                seen += 1
        self.assertGreater(seen, 0)

    def test_lease_recovery_abandons_old_run_which_cannot_publish(self):
        self.collect()
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            job = gen.enqueue(db, scope, "feed", "slot-1")
            old = gen.lease(db, scope, job["id"])
            with self.assertRaisesRegex(Denied, "conflict"):
                gen.lease(db, scope, job["id"])
        self.now += gen.LEASE_MS
        with self.store.host_operation(self.store.worker_scope()) as db:
            new = gen.lease(db, self.store.current_scope(db), job["id"])
        self.assertNotEqual(old.run_id, new.run_id)
        states = dict(self.rows("SELECT id,state FROM generation_runs"))
        self.assertEqual(states[old.run_id], "abandoned")
        raw = rt.run_local(old.runtime, [PYTHON, self.script], pipe.build_request(old),
                           verify_isolation=lambda _: True, sandbox=SANDBOX)
        with self.assertRaisesRegex(Denied, "forbidden"):
            with self.store.host_operation(self.store.worker_scope()) as db:
                composition = pipe.compose_feed(db, old, pipe.parse_output(raw), now=self.now,
                                                edition_kind="manual", timezone="UTC")
                pub.publish(db, self.store.current_scope(db), composition.publication,
                            **gen.ports(old, hashlib.sha256(raw).hexdigest()))
        with self.store.host_operation(self.store.worker_scope()) as db:
            self.assertFalse(gen.finish(db, self.store.current_scope(db), old, "failed", "late"))

    def test_epoch_change_during_inference_fails_closed(self):
        self.collect()
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            plan = gen.lease(db, scope, gen.enqueue(db, scope, "feed", "slot-1")["id"])
        self.new_grant("source-unrelated", None, operations=("read",))
        self.assertEqual(self.rows("SELECT state FROM generation_jobs")[0][0], "cancelled")
        self.assertEqual(self.rows("SELECT state FROM generation_runs")[0][0], "abandoned")
        with self.store.host_operation(self.store.worker_scope()) as db:
            with self.assertRaisesRegex(Denied, "forbidden"):
                gen.ports(plan, "0" * 64)["verify_generation"](
                    db, self.store.current_scope(db), "feed", plan.generation, plan.idempotency_key)

    def test_no_runtime_or_revoked_runtime_is_unavailable(self):
        self.collect()
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.revoke_runtime(db, self.store.current_scope(db), self.runtime["id"], self.runtime["revision"],
                               verify_local=self.verify_local)
        result = self.generate()
        self.assertEqual((result["outcome"], result["reason"]), ("unavailable", "unavailable"))
        self.assertEqual(self.status()["phase"], "unavailable")
        # The phone learns the state through a generation_status row; no
        # content (edition, post, proposal) may be published.
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes"
                                   " WHERE entity_kind!='generation_status'")[0][0], 0)
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes"
                                   " WHERE entity_kind='generation_status'")[0][0], 1)

    def test_runtime_identity_and_isolation_are_required(self):
        self.collect()
        result = self.generate(isolation=False)
        self.assertEqual((result["outcome"], result["reason"]), ("failed", "local_isolation_unverified"))
        tampered = self.program("normal", name="normal")  # rewrite identical, then modify
        with open(tampered, "a", encoding="utf-8") as handle:
            handle.write("\n# changed\n")
        result = self.generate(slot="slot-2")
        self.assertEqual((result["outcome"], result["reason"]), ("failed", "runtime_digest_mismatch"))
        link = self.programs / "link.py"
        link.symlink_to(self.script)
        with self.assertRaises(rt.InferenceFailure):
            rt.program_digest(str(link))
        # Failed runs publish only their status rows; no content may leak.
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes"
                                   " WHERE entity_kind!='generation_status'")[0][0], 0)
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes"
                                   " WHERE entity_kind='generation_status'")[0][0], 2)

    def test_bad_output_is_rejected_and_nothing_published(self):
        self.collect()
        for slot, mode, reason, retry in (("s-garbage", "garbage", "output_rejected", False),
                                          ("s-unknown", "unknown_ref", "output_rejected", False),
                                          ("s-flood", "flood", "response_oversized", False),
                                          ("s-crash", "crash", "runtime_failed", True)):
            with self.subTest(mode=mode):
                script = self.program(mode)
                self.register(script)
                result = self.generate(slot=slot, script=script)
                self.assertEqual((result["outcome"], result["reason"]), ("failed", reason))
                job = self.rows("SELECT retry_at_ms FROM generation_jobs WHERE id=?", (result["job_id"],))[0]
                self.assertEqual(job[0] is not None, retry)
        self.assertEqual(self.rows("SELECT COUNT(*) FROM publication_changes"
                                   " WHERE entity_kind!='generation_status'")[0][0], 0)
        empty = self.program("empty")
        self.register(empty)
        self.assertEqual(self.generate(slot="s-empty", script=empty)["outcome"], "empty")
        self.assertEqual(self.status()["output_class"], "none")

    def test_retry_is_bounded_and_backs_off(self):
        self.collect()
        crash = self.program("crash")
        self.register(crash)
        first = self.generate(slot="s", script=crash)
        self.assertEqual(self.status()["phase"], "waiting")
        self.assertEqual(self.generate(slot="s", script=crash)["outcome"], "busy")  # backoff not elapsed
        for _ in range(2):
            self.now += 10 * gen.RETRY_BASE_MS
            self.generate(slot="s", script=crash)
        job = self.rows("SELECT state,attempt,retry_at_ms FROM generation_jobs WHERE id=?", (first["job_id"],))[0]
        self.assertEqual(tuple(job), ("failed", 3, None))
        self.assertEqual(self.status()["phase"], "failed")

    def test_daily_run_budget(self):
        self.collect()
        crash = self.program("crash")
        self.register(crash)
        manual_limit = gen.DAILY_RUN_LIMIT - gen.SCHEDULED_RESERVE
        for index in range(manual_limit):
            self.generate(slot=f"budget-{index}", script=crash)
        # Manual runs stop at the reserve; scheduled daily slots keep
        # the remaining headroom up to the full cap.
        result = self.generate(slot="budget-over", script=crash)
        self.assertEqual((result["outcome"], result["reason"]), ("failed", "rate_limited"))
        for index in range(gen.SCHEDULED_RESERVE):
            result = self.generate(slot=f"daily-budget-h{index}", script=crash)
            self.assertNotEqual(result["reason"], "rate_limited")
        result = self.generate(slot="daily-budget-over", script=crash)
        self.assertEqual((result["outcome"], result["reason"]), ("failed", "rate_limited"))

    # --- event-driven freshness (Task 12) ------------------------------------
    def trigger(self, kind, subject, fact, advance_ms=0):
        self.now += advance_ms
        with self.store.host_operation(self.store.worker_scope()) as db:
            return gen.material_change(db, self.store.current_scope(db),
                                       dict(kind=kind, subject=subject, fact=fact))

    def trigger_row(self, kind, fact):
        return self.rows("SELECT created_ms,job_id FROM feed_event_triggers WHERE fact_key=?",
                         ("evt." + gen._digest([kind, fact])[:40],))

    def test_event_trigger_requires_eligible_kind_and_fact(self):
        # Noise is not a trigger.
        self.assertIsNone(self.trigger("chat", "new shoes", "subject:new shoes"))
        self.assertIsNone(self.trigger("email", "", "subject:"))
        self.assertIsNone(self.trigger("email", "a", ""))

    def test_event_trigger_enqueues_a_feed_job_only(self):
        # An event enqueues a 'feed' surface job — never a
        # notification or another surface.
        job = self.trigger("deadline", "Grant due 2026-12-20", "date:2026-12-20")
        self.assertEqual(job["surface"], "feed")
        self.assertTrue(job["slot_key"].startswith("event-"))
        self.assertEqual(self.rows("SELECT COUNT(*) FROM generation_jobs WHERE surface!='feed'")[0][0], 0)

    def test_event_coalescing_within_fifteen_minutes(self):
        # A repeated trigger for the same fact within the window
        # reuses the existing job instead of creating a new edition.
        first = self.trigger("release", "Harborlight 2.4 released", "version:2.4")
        second = self.trigger("release", "Harborlight 2.4 released", "version:2.4",
                              advance_ms=5 * 60 * 1000)
        self.assertEqual(first["id"], second["id"])
        self.assertEqual(len(self.trigger_row("release", "version:2.4")), 1)

    def test_event_rate_limit_one_edition_per_hour(self):
        # Different facts within the same hour coalesce into one
        # event-driven edition (idempotent hourly slot).
        a = self.trigger("deadline", "Grant due 2026-12-20", "date:2026-12-20")
        b = self.trigger("need", "Plan garden visit", "subject:plan garden visit",
                         advance_ms=20 * 60 * 1000)
        self.assertEqual(a["id"], b["id"])

    def test_event_suppressed_within_retention(self):
        # A fact handled by a recent edition is not re-triggered.
        self.trigger("release", "Harborlight 2.4 released", "version:2.4")
        self.assertIsNone(self.trigger("release", "Harborlight 2.4 released", "version:2.4",
                                       advance_ms=30 * 60 * 1000))

    def test_event_retrigger_after_retention(self):
        # After the retention window a genuinely re-observed fact
        # may trigger again.
        first = self.trigger("release", "Harborlight 2.4 released", "version:2.4")
        later = self.trigger("release", "Harborlight 2.4 released", "version:2.4",
                             advance_ms=25 * 60 * 60 * 1000)
        self.assertNotEqual(first["id"], later["id"])

    def test_event_trigger_leaves_scheduled_slots_untouched(self):
        # The six-hourly schedule is the fallback and is untouched.
        self.trigger("deadline", "Grant due 2026-12-20", "date:2026-12-20")
        with self.store.host_operation(self.store.worker_scope()) as db:
            scheduled = gen.enqueue(db, self.store.current_scope(db), "feed", "slot-1")
        self.assertEqual(scheduled["slot_key"], "slot-1")

    # --- runtime process controls -------------------------------------------
    def plan_for_runtime(self):
        return dict(program_digests=self.runtime["program_digests"])

    def test_deadline_kills_process_group(self):
        script = self.program("sleep")
        runtime = dict(program_digests=[rt.program_digest(PYTHON)[0], rt.program_digest(script)[0]])
        started = time.monotonic()
        with self.assertRaises(rt.InferenceFailure) as caught:
            rt.run_local(runtime, [PYTHON, script], b"{}", verify_isolation=lambda _: True,
                         seconds=2, sandbox=SANDBOX)
        self.assertEqual((caught.exception.reason, caught.exception.retryable), ("deadline_exceeded", True))
        self.assertLess(time.monotonic() - started, 10)

    def test_minimal_environment_and_request_cap(self):
        self.collect()
        env = self.program("env")
        self.register(env)
        self.assertEqual(self.generate(slot="env", script=env)["outcome"], "published")
        with self.assertRaises(rt.InferenceFailure) as caught:
            rt.run_local(self.plan_for_runtime(), [PYTHON, self.script], b"x" * (64 * 1024 + 1),
                         verify_isolation=lambda _: True, sandbox=SANDBOX)
        self.assertEqual(caught.exception.reason, "request_oversized")

    @unittest.skipUnless(SANDBOX, "macOS sandbox-exec not available")
    def test_sandbox_denies_network_and_file_writes(self):
        server = socket.socket()
        server.bind(("127.0.0.1", 0))
        server.listen()
        self.addCleanup(server.close)
        request = json.dumps(dict(recipe="feed", max_items=1, evidence=[])).encode()
        for mode in ("net", "write"):
            with self.subTest(mode=mode):
                script = self.program(mode, port=server.getsockname()[1])
                runtime = dict(program_digests=[rt.program_digest(PYTHON)[0], rt.program_digest(script)[0]])
                out = rt.run_local(runtime, [PYTHON, script], request, verify_isolation=lambda _: True)
                self.assertEqual(json.loads(out), {"items": []})
                # Control: without the sandbox the same program reaches the socket / writes.
                with self.assertRaises(rt.InferenceFailure):
                    rt.run_local(runtime, [PYTHON, script], request, verify_isolation=lambda _: True,
                                 sandbox=False)

    @unittest.skipUnless(SANDBOX, "macOS sandbox-exec not available")
    def test_native_profile_denies_user_and_temp_reads(self):
        self.assertTrue(rt._is_macho("/bin/cat"))
        self.assertFalse(rt._is_macho(self.script))
        with self.assertRaises(rt.InferenceFailure):
            rt.native_command("relative/bin")
        secret = self.root / "secret.txt"
        secret.write_text("do-not-leak", encoding="utf-8")
        cmd = rt.native_command("/bin/cat") + [str(secret)]
        res = subprocess.run(cmd, capture_output=True, timeout=10,
                             env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(res.stdout, b"")
        ok = subprocess.run(rt.native_command("/usr/bin/true"), capture_output=True, timeout=10,
                            env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
        self.assertEqual(ok.returncode, 0)

    def test_status_is_schema_valid_in_every_phase(self):
        self.assertEqual(self.status()["phase"], "idle")
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.enqueue(db, self.store.current_scope(db), "feed", "slot-1")
        self.assertEqual(self.status()["phase"], "waiting")
        self.collect()
        self.generate()
        self.assertEqual(self.status()["phase"], "ready")
        self.assertEqual(self.status("ideas")["phase"], "idle")

    def test_ledger_functions_require_owner_transaction_and_current_scope(self):
        with self.assertRaisesRegex(Denied, "forbidden"):
            gen.enqueue(self.store.db, self.store.worker_scope(), "feed", "slot-1")
        stale = dict(self.store.worker_scope(), authorization_epoch=1)
        with self.store.host_operation(self.store.worker_scope()) as db:
            with self.assertRaisesRegex(Denied, "stale_epoch"):
                gen.enqueue(db, stale, "feed", "slot-1")
            with self.assertRaisesRegex(Denied, "unavailable"):
                gen.migrate(db)


class EvidenceSelectionTests(unittest.TestCase):
    def record(self, rid, source_id, text, category, *, web=False):
        return dict(record_id=rid, revision="r", source_id=source_id,
                    grant_id="g", grant_revision="gr", category=category,
                    sensitivity="personal", text=text, source_time=None,
                    sequence=0, web=web)

    def buckets(self, **kwargs):
        buckets = {purpose: [] for purpose in gen._PURPOSE_ORDER}
        for purpose, records in kwargs.items():
            buckets[purpose] = list(records)
        return buckets

    def test_purpose_classification(self):
        self.assertEqual(gen._evidence_purpose("messaging", web=False), "conversation")
        self.assertEqual(gen._evidence_purpose("email", web=False), "immediate")
        self.assertEqual(gen._evidence_purpose("calendar", web=False), "immediate")
        self.assertEqual(gen._evidence_purpose("memory", web=False), "context")
        self.assertEqual(gen._evidence_purpose("notes", web=False), "context")
        self.assertEqual(gen._evidence_purpose("email", web=True), "external")
        self.assertEqual(gen._evidence_purpose("unlisted", web=False), "explore")

    def test_soft_allocation_keeps_both_purposes_represented(self):
        immediate = [self.record("m%d" % i, "mail", "Email %d" % i, "email")
                     for i in range(20)]
        context = [self.record("c%d" % i, "memory", "Preference %d" % i, "memory")
                   for i in range(20)]
        chosen = gen._select_bounded(self.buckets(immediate=immediate, context=context),
                                     max_records=24, max_bytes=12000)
        categories = {c["category"] for c in chosen}
        self.assertEqual(categories, {"email", "memory"})

    def test_older_context_retrievable_even_when_not_most_recent(self):
        # Acceptance: a current development (recent email) can retrieve an
        # older supporting preference (context) even when the preference is not
        # among the most recent records. 40 recent emails would fill a
        # recency-only top-24; the old preference must still be selected.
        immediate = [self.record("m%d" % i, "mail-%d" % (i % 8), "Email %d" % i, "email")
                     for i in range(40)]
        context = [self.record("pref1", "memory", "I prefer quiet local events.", "memory")]
        chosen = gen._select_bounded(self.buckets(immediate=immediate, context=context),
                                     max_records=24, max_bytes=12000)
        self.assertIn("pref1", {c["record_id"] for c in chosen})

    def test_unused_capacity_flows_to_other_groups(self):
        # A single context record leaves most of its 5-slot allocation
        # unused; capacity flows back, but overflow is family-capped:
        # mail may not take 23 of 24 slots and starve every other
        # family. The run stays smaller rather than mail-dominated.
        immediate = [self.record("m%d" % i, "mail-%d" % (i % 8), "Email %d" % i, "email")
                     for i in range(40)]
        context = [self.record("pref1", "memory", "One preference.", "memory")]
        chosen = gen._select_bounded(self.buckets(immediate=immediate, context=context),
                                     max_records=24, max_bytes=12000)
        self.assertEqual(sum(1 for c in chosen if c["category"] == "email"), 8)
        self.assertIn("pref1", {c["record_id"] for c in chosen})
        self.assertEqual(len(chosen), 9)

    def test_mail_cannot_starve_other_families(self):
        # Bucket fairness: 40 mail records share the immediate purpose
        # with calendar/reminders and must not take all its slots, nor
        # the overflow, ahead of messages/context seeds.
        mail = [self.record("m%d" % i, "mail-%d" % (i % 8), "Email %d" % i, "email")
                for i in range(40)]
        event = dict(self.record("event", "calendar", "# Workshop", "calendar"),
                     agenda_kind="calendar")
        reminder = dict(self.record("reminder", "reminders", "# Form", "calendar"),
                        agenda_kind="reminders")
        chats = [self.record("chat%d" % i, "messages", "Chat %d" % i, "messaging")
                 for i in range(10)]
        context = [self.record("pref1", "memory", "One preference.", "memory")]
        chosen = gen._select_bounded(
            self.buckets(immediate=mail + [event, reminder],
                         conversation=chats, context=context),
            max_records=24, max_bytes=12000)
        ids = {c["record_id"] for c in chosen}
        self.assertTrue({"event", "reminder", "pref1"} <= ids)
        self.assertTrue(any(c["category"] == "messaging" for c in chosen))
        self.assertLessEqual(
            sum(1 for c in chosen if c["category"] == "email"), 8)

    def test_upcoming_agenda_survives_mail_pressure_and_anchors_bundles(self):
        from types import SimpleNamespace

        now = 1767225600000  # 2026-01-01 UTC
        mail = [self.record("m%d" % i, "mail%d" % (i % 2), "Email %d" % i, "email") for i in range(20)]
        event = dict(self.record("event", "calendar", "# Workshop", "calendar"),
                     agenda_kind="calendar", due_at="2026-01-05T11:00:00+01:00")
        reminder = dict(self.record("reminder", "reminders", "# Submit workshop form", "calendar"),
                        agenda_kind="reminders", due_at="2026-01-03T11:00:00+01:00")
        later = dict(event, record_id="later", due_at="2026-01-06T11:00:00+01:00")
        past = dict(reminder, record_id="past", due_at="2025-12-30T11:00:00+01:00")
        # Family round-robin alone already keeps the agenda seeds in
        # the bucket; prioritisation additionally puts them first.
        self.assertIn("event", {e["record_id"] for e in gen._select_bounded(
            self.buckets(immediate=mail + [event, reminder]), max_records=5, max_bytes=12000)})
        chosen = gen._select_bounded(self.buckets(
            immediate=gen._prioritize_agenda(mail + [event, reminder, later, past], now)),
            max_records=5, max_bytes=12000)
        self.assertEqual([e["record_id"] for e in chosen[:2]], ["reminder", "event"])
        self.assertEqual(len(chosen), 5)
        self.assertFalse(later.get("timely_agenda") or past.get("timely_agenda"))
        messages = [self.record("chat%d" % i, "messages", "Chat %d" % i, "messaging") for i in range(4)]
        body = json.loads(pipe.build_request(SimpleNamespace(surface="feed", evidence=messages + chosen)))
        self.assertEqual(body["max_output_tokens"], 1800)
        # Agenda seeds survive selection and lead the evidence, but
        # never anchor a bundle: a seed-primary bundle is the
        # restatement shape the guard rejects. They reach the model
        # as seeds / join-pair seeds only.
        primaries = [b["primary"]["record_id"] for b in body["bundles"]
                     if b["primary"]]
        self.assertNotIn("reminder", primaries)
        self.assertNotIn("event", primaries)
        self.assertEqual(body["evidence"][0]["due_at"], reminder["due_at"])
        self.assertTrue(body["seeds"])
        self.assertTrue(all(seed["role"] == "seed_not_a_post"
                            for seed in body["seeds"]))

    def test_total_byte_limit_enforced(self):
        big = [self.record("b%d" % i, "src-%d" % (i % 8), "x" * 2000, "email")
               for i in range(30)]
        chosen = gen._select_bounded(self.buckets(immediate=big),
                                     max_records=24, max_bytes=12000)
        total = sum(len(c["text"].encode("utf-8")) for c in chosen)
        self.assertLessEqual(total, 12000)
        self.assertGreaterEqual(len(chosen), 5)   # soft immediate allocation fits


if __name__ == "__main__":
    unittest.main()
