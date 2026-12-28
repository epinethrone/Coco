# Feed and Ideas host

Runs on the owner's Mac beside Hermes. Setup: [docs/feed-and-ideas.md](../../docs/feed-and-ideas.md).

| Part | Files |
|---|---|
| Private store, grants, signed requests | `coco_worker.py`, `reads.py`, `publication.py` |
| Pairing | `pairing.py`, and [docs/personalization-pairing.md](../../docs/personalization-pairing.md) |
| Reading granted sources | `collector_adapters.py`, `connector_cli.py`, `interest_history.py` |
| Finding and dating articles | `channel_registry.py`, `publisher_feeds.py`, `trusted_dating.py`, `web_discovery.py` |
| Writing posts and ideas | `generation*.py`, `apple/LocalModel.swift` |
| Dashboard routes | `ingress.py`, mounted by `host-extension/coco-host.patch` |

Rules that hold everywhere:

- Every read needs a live grant that matches the source, provider and tool. It is checked again after
  the read and before the write.
- Requests and responses are signed with Ed25519. A nonce is spent before the work starts.
- One owner holds the store's database connection. Revoking a grant removes what came from it in the
  same transaction.
- The writer runs without network or file access and has a hard 1800-token cap.
