"""Cross-language check against the host's own ADR-072 code (synthetic keys).

sign:   host-style response signature over golden-sync.json -> cross.json
verify: verify Swift-produced request headers with host parse_proof/transcript
"""
import base64, json, sys
sys.path.insert(0, sys.argv[2])  # repo root
from host.personalization import coco_worker as w
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives import serialization

mode, root, scratch = sys.argv[1], sys.argv[2], sys.argv[3]
if mode == "sign":
    key = Ed25519PrivateKey.generate()
    body = open(root + "/contracts/personalization/v1/golden-sync.json", "rb").read()
    nonce = w.b64(b"\x05" * 32)
    message = ("\n".join(("COCO-PERSONALIZATION-RESPONSE-V1", "POST", "/v1/sync", "enroll-host",
        "install-a", "scope-a", "profile-a", nonce, "200", "3", w.body_hash(body))) + "\n").encode()
    raw = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    json.dump({"public_key": w.b64(raw), "nonce": nonce, "enrollment": "enroll-host", "epoch": "3",
               "cache_control": "no-store, private", "signature": w.b64(key.sign(message))},
              open(scratch + "/cross.json", "w"))
    print("signed")
else:
    data = json.load(open(scratch + "/request.json"))
    body = base64.b64decode(data["body"])
    headers = [(k.encode("ascii"), v.encode("ascii")) for k, v in data["headers"]]
    proof = w.parse_proof(headers)
    public = Ed25519PublicKey.from_public_bytes(w.decode64(data["public_key"], 32))
    public.verify(w.decode64(proof.signature, 64), proof.transcript("/v1/sync", w.body_hash(body)))
    envelope = json.loads(body)
    assert envelope["kind"] == "sync_request" and envelope["scope"]["authorization_epoch"] == 3
    assert set(envelope["data"]) == {"mode", "cursor", "base_watermark", "limit"}
    print("host verified Swift request proof:", proof.enrollment_id, proof.issued_at)
