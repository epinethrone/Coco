"""Contract-level synthetic probes; no installed host, provider, or native app."""
import base64
import copy
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from jsonschema import Draft202012Validator, FormatChecker
from jsonschema.exceptions import ValidationError
from produce import produce
from produce_execution import execution_chain

HERE = Path(__file__).resolve().parent
VALIDATOR = Draft202012Validator(json.loads((HERE / "schema.json").read_text()), format_checker=FormatChecker())

def load(name):
    return json.loads((HERE / name).read_text())

def require(condition):
    if not condition:
        raise ValueError("contract rejected")

def hash_text(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()

def validate_binding(authority, chain):
    """Synthetic authority comparison oracle; trusted authority is fixture-only."""
    for e in chain.values():
        VALIDATOR.validate(e)
        require(e["scope"] == authority["scope"])
    p = authority["proposal"]
    v = chain["validation_request"]["data"]
    result = chain["validation"]["data"]
    b = result["binding"]
    require(p["readiness"] == result["readiness"] == "ready" and b is not None)
    require(p["execution_offer"]["mode"] == v["intent"]["mode"] == b["intent"]["mode"] == "user_authored")
    require(v["intent"]["text"].encode("utf-8") == b["intent"]["text"].encode("utf-8") == authority["intent"]["text"].encode("utf-8"))
    text = b["intent"]["text"]
    require(0 < len(text) <= 4000 and len(text.encode("utf-8")) <= 8192)
    require(b["intent"]["sha256"] == hash_text(text))
    require(v["proposal_id"] == b["proposal_id"] == p["id"] and v["revision"] == b["proposal_revision"] == p["revision"])
    require(v["target"] == b["target"] == authority["target"])
    require(b["sources"] == p["sources"] and b["requirements"] == p["requirements"] and b["enrollment_id"] == authority["enrollment_id"])
    require(b["issued_at"] <= authority["now"] < b["expires_at"] == authority["expiry"])
    q = chain["confirmation_request"]["data"]
    c = chain["confirmation"]["data"]
    d = chain["dispatch"]["data"]
    require(q["binding_id"] == c["binding_id"] == d["binding_id"] == b["id"])
    require(q["target"] == c["target"] == d["target"] == b["target"])
    require(q["intent_hash"] == c["intent_hash"] == d["intent_hash"] == b["intent"]["sha256"])
    require(c["request_id"] == q["request_id"] and c["enrollment_id"] == b["enrollment_id"])
    require(d["confirmation_id"] == c["confirmation_id"] and d["text"].encode("utf-8") == text.encode("utf-8") and hash_text(d["text"]) == b["intent"]["sha256"])
    require(c["confirmed_at"] <= authority["now"] < c["expires_at"] <= b["expires_at"])
    require(chain["status_request"]["data"]["client_send_id"] == d["client_send_id"])
    for key, state in (("reservation", "reserved"), ("accepted", "accepted"), ("uncertain", "uncertain")):
        r = chain[key]["data"]
        require(r["state"] == state and r["binding_epoch"] == authority["scope"]["authorization_epoch"])
        require(all(r[k] == d[k] for k in ("client_send_id", "confirmation_id", "binding_id", "target", "intent_hash")))

class AdmissionOracle:
    """Tiny SQLite test oracle for one-use CAS; not production dispatch or DB schema."""
    def __init__(self, path, authority, chain):
        self.path, self.chain = path, chain
        with sqlite3.connect(path) as db:
            db.executescript("""
            CREATE TABLE authority(value TEXT NOT NULL);
            CREATE TABLE confirmation(binding TEXT PRIMARY KEY, request TEXT UNIQUE, id TEXT UNIQUE, consumed TEXT);
            CREATE TABLE send(id TEXT PRIMARY KEY, confirmation TEXT UNIQUE, payload TEXT NOT NULL, state TEXT NOT NULL);
            """)
            db.execute("INSERT INTO authority VALUES (?)", (json.dumps(authority),))
    def update(self, authority):
        with sqlite3.connect(self.path) as db:
            db.execute("UPDATE authority SET value=?", (json.dumps(authority),))
    def confirm(self, request_id):
        with sqlite3.connect(self.path, timeout=5) as db:
            db.execute("BEGIN IMMEDIATE")
            authority = json.loads(db.execute("SELECT value FROM authority").fetchone()[0])
            validate_binding(authority, self.chain)
            b = self.chain["validation"]["data"]["binding"]
            row = db.execute("SELECT request,id FROM confirmation WHERE binding=?", (b["id"],)).fetchone()
            if row:
                require(row[0] == request_id)
                return row[1]
            cid = self.chain["confirmation"]["data"]["confirmation_id"]
            db.execute("INSERT INTO confirmation VALUES (?,?,?,NULL)", (b["id"], request_id, cid))
            return cid
    def reserve(self, dispatch):
        with sqlite3.connect(self.path, timeout=5) as db:
            db.execute("BEGIN IMMEDIATE")
            authority = json.loads(db.execute("SELECT value FROM authority").fetchone()[0])
            chain = copy.deepcopy(self.chain)
            chain["dispatch"]["data"] = dispatch
            # A send ID is client-allocated, not part of pre-confirmation intent. Set synthetic receipt IDs for this attempted send; the DB CAS, not an arbitrary fixture ID, must reject reuse.
            chain["status_request"]["data"]["client_send_id"] = dispatch["client_send_id"]
            for k in ("reservation","accepted","uncertain"):
                chain[k]["data"]["client_send_id"] = dispatch["client_send_id"]
            # Trusted binding still forbids alternate target/text.
            validate_binding(authority, chain)
            payload = json.dumps(dispatch, sort_keys=True, separators=(",", ":"))
            row = db.execute("SELECT payload,state FROM send WHERE id=?", (dispatch["client_send_id"],)).fetchone()
            if row:
                require(row[0] == payload)
                return "status:" + row[1]
            changed = db.execute("UPDATE confirmation SET consumed=? WHERE id=? AND binding=? AND consumed IS NULL",
                (dispatch["client_send_id"], dispatch["confirmation_id"], dispatch["binding_id"])).rowcount
            require(changed == 1)
            db.execute("INSERT INTO send VALUES (?,?,?,?)", (dispatch["client_send_id"], dispatch["confirmation_id"], payload, "reserved"))
            return "new:reserved"
    def uncertain(self, send_id):
        with sqlite3.connect(self.path) as db:
            db.execute("UPDATE send SET state='uncertain' WHERE id=?", (send_id,))

class DeltaOracle:
    """Cross-page fixture oracle, only exercises ordered delta transaction rules."""
    def __init__(self):
        self.scope = produce()["scope"]
        self.scanned = self.committed = 0
        self.pinned = None
        self.open_id = None
        self.open_end = 0
        self.seen = set()
        self.staged = []
        self.visible = {}
        self.hidden = set()
    def apply(self, envelope):
        # Stage a candidate copy so malformed pages cannot advance state.
        candidate = copy.deepcopy(self)
        candidate._apply(envelope)
        self.__dict__.update(candidate.__dict__)
    def _apply(self, envelope):
        VALIDATOR.validate(envelope)
        require(envelope["scope"] == self.scope)
        p = envelope["data"]
        require(p["mode"] == "delta" and p["base_watermark"] == self.scanned)
        w = p["pinned_watermark"]
        if self.pinned is None: self.pinned = w
        require(w == self.pinned)
        require(self.scanned <= p["end_watermark"] <= w and self.committed <= p["complete_watermark"] <= p["end_watermark"])
        require(p["has_more"] == (p["cursor"] is not None))
        prior = self.scanned
        for c in p["changes"]:
            s, tx, end = c["sequence"], c["transaction_id"], c["transaction_end_sequence"]
            require(prior < s <= p["end_watermark"] and s <= end <= w)
            if self.open_id is not None and s <= self.open_end:
                require(tx == self.open_id and end == self.open_end)
            else:
                require(tx not in self.seen)
                self.seen.add(tx)
                self.open_id, self.open_end = tx, end
            prior = s
            e = c["entity"]
            k = (e["entity_kind"], e["id"]) if c["operation"] == "remove" else (c["entity_kind"], e["id"])
            if c["operation"] == "remove":
                self.hidden.add(k)
                self.visible.pop(k, None)
            else:
                require(k not in self.hidden)
                self.staged.append((end, k, e))
        if self.open_id is not None and self.open_end <= p["end_watermark"]:
            require(self.open_end <= p["complete_watermark"])
        self.visible.update((k,e) for end,k,e in self.staged if end <= p["complete_watermark"] and k not in self.hidden)
        self.staged = [(end,k,e) for end,k,e in self.staged if end > p["complete_watermark"]]
        self.scanned, self.committed = p["end_watermark"], p["complete_watermark"]
        if not p["has_more"]:
            require(self.scanned == self.committed == w and not self.staged)

def split_page():
    all_rows = produce()
    one, two = copy.deepcopy(all_rows), copy.deepcopy(all_rows)
    one["data"].update(end_watermark=2, complete_watermark=0, cursor="cursor-a", has_more=True, changes=all_rows["data"]["changes"][:2])
    two["data"].update(base_watermark=2, changes=all_rows["data"]["changes"][2:])
    return one, two

class ExecutionContract(unittest.TestCase):
    def test_execution_golden_and_swift(self):
        authority, chain = load("golden-execution-input.json"), execution_chain()
        self.assertEqual(chain, load("golden-execution.json"))
        validate_binding(authority, chain)
        with tempfile.TemporaryDirectory() as tmp:
            executable = Path(tmp) / "execution-decode"
            subprocess.run(["swiftc", str(HERE / "DecodeExecution.swift"), "-o", str(executable)], check=True)
            def run(a,c,ok):
                result = subprocess.run([str(executable)], input=json.dumps(dict(authority=a,chain=c)).encode(), capture_output=True)
                self.assertEqual(result.returncode == 0, ok, result.stderr.decode())
            run(authority,chain,True)
            # Negative control: Swift String == equates canonical Unicode
            # equivalents, but a confirmed instruction binds exact UTF-8 bytes.
            aa, cc = copy.deepcopy(authority), copy.deepcopy(chain)
            nfc = "Caf\u00e9 checklist."
            nfd = "Cafe\u0301 checklist."
            h = hash_text(nfc)
            aa["intent"]["text"] = nfc
            cc["validation_request"]["data"]["intent"]["text"] = nfc
            cc["validation"]["data"]["binding"]["intent"].update(text=nfc,sha256=h)
            for k in ("confirmation_request","confirmation","dispatch","reservation","accepted","uncertain"):
                cc[k]["data"]["intent_hash"] = h
            cc["dispatch"]["data"]["text"] = nfc
            validate_binding(aa,cc)
            run(aa,cc,True)
            self.assertNotEqual(nfc.encode("utf-8"),nfd.encode("utf-8"))
            for path in (("dispatch","data","text"),("validation_request","data","intent","text")):
                mutant = copy.deepcopy(cc)
                node = mutant
                for key in path[:-1]: node = node[key]
                node[path[-1]] = nfd
                with self.assertRaises(ValueError): validate_binding(aa,mutant)
                run(aa,mutant,False)
            cases = [
              ("chain", ["validation_request","data","intent","mode"], "model_generated"),
              ("chain", ["validation_request","data","intent","mode"], "reviewed_template"),
              ("authority", ["proposal","execution_offer","mode"], "unavailable"),
              ("chain", ["dispatch","data","target","session_id"], "other-session"),
              ("chain", ["dispatch","data","target","session_incarnation"], "other-incarnation"),
              ("chain", ["dispatch","data","text"], "Edited instruction"),
              ("chain", ["dispatch","data","intent_hash"], "0"*64),
              ("chain", ["confirmation","scope","authorization_epoch"], 2),
              ("authority", ["proposal","sources",0,"grant_revision"], "rotated-grant"),
              ("authority", ["proposal","sources",0,"revision"], "changed-source"),
              ("authority", ["proposal","requirements",0,"revision"], "changed-capability"),
              ("authority", ["proposal","requirements",0,"connection_revision"], "changed-connection"),
              ("authority", ["proposal","requirements",0,"operation_id"], "other.operation"),
              ("authority", ["now"], "2026-01-01T10:03:00.000Z"),
              ("chain", ["accepted","data","host_receipt_id"], None),
              ("chain", ["uncertain","data","host_receipt_id"], "forged-host"),
            ]
            for side,path,value in cases:
                with self.subTest(side=side,path=path):
                    aa, cc = copy.deepcopy(authority), copy.deepcopy(chain)
                    node = aa if side == "authority" else cc
                    for part in path[:-1]: node = node[part]
                    node[path[-1]] = value
                    with self.assertRaises((ValueError,TypeError,KeyError,ValidationError)):
                        validate_binding(aa,cc)
                    run(aa,cc,False)

    def test_structural_relationships(self):
        chain = execution_chain()
        for key,path,value in [
            ("validation",["data","binding"],None),
            ("validation",["data","readiness"],"blocked"),
            ("validation",["data","binding","requirements",0,"connection_revision"],None),
            ("validation",["data","binding","requirements",0,"capability_grant_id"],None),
            ("accepted",["data","host_receipt_id"],None),
            ("uncertain",["data","host_receipt_id"],"fake"),
            ("reservation",["data","admission_id"],None),
        ]:
            e = copy.deepcopy(chain[key])
            node=e
            for part in path[:-1]: node=node[part]
            node[path[-1]]=value
            self.assertFalse(VALIDATOR.is_valid(e), (key,path))
        idea=copy.deepcopy(produce())
        idea["data"]["changes"][2]["entity"]["execution_offer"]={"mode":"unavailable"}
        self.assertFalse(VALIDATOR.is_valid(idea))

    def test_one_use_concurrent_and_ambiguous(self):
        authority, chain = load("golden-execution-input.json"), execution_chain()
        with tempfile.TemporaryDirectory() as tmp:
            oracle = AdmissionOracle(str(Path(tmp)/"oracle.sqlite"), authority, chain)
            with ThreadPoolExecutor(max_workers=2) as pool:
                self.assertEqual(list(pool.map(oracle.confirm, ["confirm-request-a"]*2)), ["confirmation-a"]*2)
            with self.assertRaises(ValueError): oracle.confirm("different-request")
            d = chain["dispatch"]["data"]
            with ThreadPoolExecutor(max_workers=2) as pool:
                values=list(pool.map(oracle.reserve, [d,d]))
            self.assertCountEqual(values, ["new:reserved","status:reserved"])
            oracle.uncertain(d["client_send_id"])
            self.assertEqual(oracle.reserve(d), "status:uncertain")
            with self.assertRaises(ValueError): oracle.reserve(dict(d,client_send_id="new-send"))
            with self.assertRaises((ValueError,ValidationError)): oracle.reserve(dict(d,text="changed"))
            changed=copy.deepcopy(authority)
            changed["scope"]["authorization_epoch"]+=1
            oracle.update(changed)
            with self.assertRaises(ValueError): oracle.reserve(d)
            # Two distinct send IDs racing for one confirmation: exactly one reserves.
            fresh = AdmissionOracle(str(Path(tmp)/"competing.sqlite"), authority, chain)
            fresh.confirm("confirm-request-a")
            def attempt(send):
                try: return fresh.reserve(dict(d, client_send_id=send))
                except ValueError: return "denied"
            with ThreadPoolExecutor(max_workers=2) as pool:
                self.assertCountEqual(list(pool.map(attempt, ["send-one","send-two"])), ["new:reserved","denied"])

    def test_split_transaction_and_revocation(self):
        one,two=split_page()
        oracle=DeltaOracle()
        oracle.apply(one)
        self.assertEqual(oracle.visible,{})
        self.assertEqual((oracle.scanned,oracle.committed),(2,0))
        for field,value in (("transaction_id","other-tx"),("transaction_end_sequence",6)):
            bad=copy.deepcopy(two)
            bad["data"]["changes"][0][field]=value
            with self.assertRaises(ValueError): oracle.apply(bad)
            self.assertEqual((oracle.scanned,oracle.committed),(2,0))
        oracle.apply(two)
        self.assertEqual(oracle.committed,5)
        self.assertIn(("feed_post","post-a"),oracle.visible)
        self.assertIn(("feed_post","post-old"),oracle.hidden)
        # Removal in a split tx hides immediately; same-epoch stale resurrection is rejected.
        o=DeltaOracle()
        a,b=split_page()
        tomb=copy.deepcopy(b["data"]["changes"][-1])
        tomb["sequence"]=1
        tomb["entity"]["id"]="post-a"
        a["data"]["changes"]=[tomb]
        o.visible[("feed_post","post-a")]={"id":"post-a"}
        o.apply(a)
        self.assertNotIn(("feed_post","post-a"),o.visible)
        stale=copy.deepcopy(b)
        stale["data"]["changes"][0]=copy.deepcopy(produce()["data"]["changes"][1])
        stale["data"]["changes"][0]["sequence"]=3
        with self.assertRaises(ValueError): o.apply(stale)
        self.assertIn(("feed_post","post-a"),o.hidden)
        self.assertEqual(o.committed,0)
        # A certified empty page may scan invisible changes but never expose staged rows.
        empty=copy.deepcopy(one)
        empty["data"]["changes"]=[]
        e=DeltaOracle()
        e.apply(empty)
        self.assertEqual(e.visible,{})
        self.assertEqual(e.scanned,2)

    def test_feedback_dimensions_and_legacy_rejection(self):
        scope=produce()["scope"]
        def env(kind,data): return dict(schema_version=1,kind=kind,scope=scope,data=data)
        def state(reaction,dismissed,interest):
            return dict(id="feedback-a",revision="feedback-r1",artifact_kind="idea_proposal",
                artifact_id="idea-a",artifact_revision="opaque-b",reaction=reaction,dismissed=dismissed,interest=interest)
        # Reference transitions: each action changes only its own dimension.
        current=state("like",True,"accepted")
        for action,key,value in (("restore","dismissed",False),("clear_reaction","reaction","none"),("clear_interest","interest","none")):
            event=env("feedback",dict(event_id="event-"+action,artifact_kind="idea_proposal",
                artifact_id="idea-a",revision="opaque-b",action=action,occurred_at="2026-01-01T10:00:00.000Z",
                previous_feedback_revision=current["revision"]))
            VALIDATOR.validate(event)
            next_state=dict(current, **{key:value})
            page=produce()
            page["data"]["changes"][3].update(entity_kind="feedback_state",entity=next_state)
            VALIDATOR.validate(page)
            for dimension in ("reaction","dismissed","interest"):
                self.assertEqual(next_state[dimension],value if dimension==key else current[dimension])
            current=next_state
        legacy=copy.deepcopy(event)
        legacy["data"]["reaction"]="clear"
        self.assertFalse(VALIDATOR.is_valid(legacy))
        invalid=copy.deepcopy(event)
        invalid["data"]["artifact_kind"]="feed_post"
        invalid["data"]["action"]="accept"
        self.assertFalse(VALIDATOR.is_valid(invalid))

    def test_detached_proof_binds_exact_bytes_route_and_response(self):
        # Real Ed25519 primitive with throwaway keys; not installed-host enrollment.
        def transcript(fields): return ("\n".join(fields)+"\n").encode()
        raw=b'{"schema_version":1}'
        nonce=base64.urlsafe_b64encode(bytes(range(32))).rstrip(b"=").decode()
        audience=["device-enrollment-a","install-a","scope-a","profile-a"]
        request=["COCO-PERSONALIZATION-V1","POST","/v1/sync",*audience,"2026-01-01T10:00:00.000Z",nonce,hashlib.sha256(raw).hexdigest()]
        response=["COCO-PERSONALIZATION-RESPONSE-V1","POST","/v1/sync",*audience,nonce,"200","3",hashlib.sha256(raw).hexdigest()]
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)
            subprocess.run(["openssl","genpkey","-algorithm","ED25519","-out",str(p/"private")],check=True,capture_output=True)
            subprocess.run(["openssl","pkey","-in",str(p/"private"),"-pubout","-out",str(p/"public")],check=True,capture_output=True)
            for original,mutations in [(request,[(2,"/v1/preview"),(6,"profile-b"),(-1,hashlib.sha256(b"changed").hexdigest())]),(response,[(2,"/v1/preview"),(-3,"403"),(-2,"4"),(-1,hashlib.sha256(b"changed").hexdigest())])]:
                (p/"message").write_bytes(transcript(original))
                subprocess.run(["openssl","pkeyutl","-sign","-inkey",str(p/"private"),"-rawin","-in",str(p/"message"),"-out",str(p/"sig")],check=True,capture_output=True)
                def verify(fields):
                    (p/"message").write_bytes(transcript(fields))
                    return subprocess.run(["openssl","pkeyutl","-verify","-pubin","-inkey",str(p/"public"),"-rawin","-in",str(p/"message"),"-sigfile",str(p/"sig")],capture_output=True).returncode == 0
                self.assertTrue(verify(original))
                for i,value in mutations:
                    altered=original.copy();altered[i]=value
                    self.assertFalse(verify(altered))

if __name__ == "__main__":
    unittest.main(verbosity=2)
