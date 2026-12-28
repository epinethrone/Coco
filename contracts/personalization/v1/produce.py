"""Synthetic reference producer, not a deployed worker. Python 3.10+."""
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent

def produce():
    # Build envelope from deterministic domain inputs, not by reading the golden page.
    scope = dict(installation_id="install-a", principal_id="principal-a",
                 profile_id="profile-a", scope_id="scope-a", authorization_epoch=3)
    now = "2026-01-01T10:00:00.000Z"
    evidence = dict(source_id="source-a", record_id="record-a", revision="opaque-r7",
                    grant_id="grant-a", grant_revision="grant-r2")
    common = dict(category="future_source_kind", title="Workshop planning", sources=[evidence],
                  preview_ids=[], offline_display_allowed=True, created_at=now, expires_at=None, semantic_key="semantic-a",
                  relevance=0.9, urgency=0.5, usefulness=0.8)
    post = dict(common, id="post-a", revision="opaque-z", edition_id="edition-a",
                body="Two benches are available.", why="A confirmed note.")
    edition = dict(id="edition-a", revision="edition-r", slot_key="slot-a", kind="morning",
                   timezone="Europe/Amsterdam", created_at=now, source_watermark=1,
                   post_ids=["post-a"], inference_mode="local", provider_id="synthetic-provider", model_id="synthetic-model", generation_run_id="synthetic-run-a")
    intent = "Prepare a checklist."
    idea = dict(common, id="idea-a", revision="opaque-b", semantic_key="semantic-b",
                summary="Plan a workshop.", detail=intent, suitability="The workshop note is relevant.",
                outcome="A checklist.", deliverables=[dict(title="Checklist", description="A list of required supplies.")],
                requirements=[dict(capability_id="capability-a", revision="cap-r1", operation_id="workspace.read", connection_id="connection-a", connection_revision="connection-r1", capability_grant_id="cap-grant-a", capability_grant_revision="cap-grant-r1")], missing_information=[], readiness="ready", readiness_reason="requirements_met",
                execution_offer=dict(mode="user_authored"), inference_mode="local", provider_id="synthetic-provider", model_id="synthetic-model", generation_run_id="synthetic-run-b")
    coverage = dict(id="coverage-a", revision="coverage-r", category="future_source_kind", source_id="source-a",
                    exists=True, configured=True, authorized=True, readable=True, retrieved_count=1,
                    indexed_count=1, contributed_count=1, status="ready", reason="content_verified",
                    checked_at=now, last_success_at=now, retry_at=None, window_start=None, window_end=None)
    tombstone = dict(entity_kind="feed_post", id="post-old", revision="old-r", reason="revoked", removed_at=now)
    rows = [("feed_edition", edition), ("feed_post", post), ("idea_proposal", idea),
            ("coverage", coverage), ("tombstone", tombstone)]
    changes = [dict(sequence=i, operation="remove" if k == "tombstone" else "upsert", entity_kind=k, entity=v, transaction_id="transaction-a", transaction_end_sequence=5)
               for i, (k, v) in enumerate(rows, 1)]
    return dict(schema_version=1, kind="sync_page", scope=scope, data=dict(
        mode="delta", base_watermark=0, end_watermark=5, complete_watermark=5, pinned_watermark=5, cursor=None, snapshot_id=None,
        has_more=False, changes=changes, generated_at=now, lease_expires_at="2026-01-01T10:15:00.000Z"))

if __name__ == "__main__":
    print(json.dumps(produce(), ensure_ascii=False, allow_nan=False, sort_keys=True))
