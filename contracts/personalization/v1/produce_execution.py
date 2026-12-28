"""Synthetic v1 execution-envelope producer. Never calls a host or model."""
import hashlib
from produce import produce

def execution_chain():
    page = produce()
    scope = page["scope"]
    proposal = page["data"]["changes"][2]["entity"]
    now, expiry = "2026-01-01T10:00:00.000Z", "2026-01-01T10:02:00.000Z"
    target = dict(session_id="session-a", session_incarnation="session-generation-a",
                  kind="existing_session", operation_id="chat.send")
    text = "Prepare a checklist."
    digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
    enrollment = "device-enrollment-a"
    def env(kind, data):
        return dict(schema_version=1, kind=kind, scope=scope, data=data)
    binding = dict(id="binding-a", proposal_id=proposal["id"], proposal_revision=proposal["revision"],
                   enrollment_id=enrollment, target=target,
                   intent=dict(mode="user_authored", text=text, sha256=digest),
                   sources=proposal["sources"], requirements=proposal["requirements"],
                   issued_at=now, expires_at=expiry)
    confirm = dict(request_id="confirm-request-a", binding_id=binding["id"], target=target, intent_hash=digest)
    confirmation = dict(confirm, confirmation_id="confirmation-a", enrollment_id=enrollment,
                        confirmed_at=now, expires_at=expiry)
    dispatch = dict(client_send_id="send-a", confirmation_id=confirmation["confirmation_id"],
                    binding_id=binding["id"], target=target, intent_hash=digest, text=text)
    receipt = dict(client_send_id=dispatch["client_send_id"], confirmation_id=dispatch["confirmation_id"],
                   binding_id=binding["id"], target=target, intent_hash=digest,
                   admission_id="admission-a", host_receipt_id=None, state="reserved",
                   reason="awaiting_host_admission", observed_at=now, binding_epoch=scope["authorization_epoch"])
    return dict(validation_request=env("idea_validation_request", dict(
                    request_id="validate-request-a", proposal_id=proposal["id"], revision=proposal["revision"],
                    target=target, intent=dict(mode="user_authored", text=text))),
                validation=env("idea_validation", dict(request_id="validate-request-a", readiness="ready",
                    reason="requirements_met", binding=binding)),
                confirmation_request=env("confirmation_request", confirm),
                confirmation=env("confirmation_receipt", confirmation),
                dispatch=env("dispatch_request", dispatch),
                reservation=env("dispatch_receipt", receipt),
                status_request=env("dispatch_status_request", dict(client_send_id=dispatch["client_send_id"])),
                accepted=env("dispatch_receipt", dict(receipt, state="accepted",
                    host_receipt_id="host-receipt-a", reason="host_accepted")),
                uncertain=env("dispatch_receipt", dict(receipt, state="uncertain", reason="delivery_unknown")))
