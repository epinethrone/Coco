# iPhone pairing

How an iPhone is enrolled for Feed and Ideas. The usual way is one scan from Settings, Devices
(second half of this page). The offline ceremony described first needs no dashboard.

Code: `host/personalization/pairing.py`, `Hermes/FeedHostProjection.swift`.

## Design

One interactive ceremony, run by the trusted local administrator in the selected profile, in one host process. No network listener, no route, no remote enrollment, no bearer token, no persisted challenge.

- **Pinned host identity.** The host signs the invitation with the installation Ed25519 key held by `ScopeStore`. The device takes that public key only from scanning the administrator's own screen. That scan is the out-of-band channel.
- **Single-use possession proof.** The device signs the exact invitation digest, which includes a fresh 32-byte challenge, the pairing ID, the scope, the epoch, the endpoint, the routes and the expiries. One response per ceremony. A response for any other ceremony fails.
- **Explicit local approval.** The device shows a 12-character comparison code. The administrator types it into the host terminal. The host compares in constant time and never prints the code. The code is 60 bits of a hash over the invitation digest and the device key. A substituted response, or an invitation carrying a substituted key, gives a different code unless an attacker finds a 2^60 second preimage within 5 minutes.
- **One-use ticket in the store transaction.** Only after the code matches does the host call `ScopeStore.enroll_verified`. `LocalPairingAuthority.verify_local` then consumes the single approved ticket inside that BEGIN IMMEDIATE transaction. It returns True only if all of these exactly match what was approved: device key, sorted routes, expiry and full scope including `authorization_epoch`. The ticket is consumed before checking, so a mismatch or a later rollback (reused key, capacity) cannot be retried.
- **Fail closed.** Any parse error, bad signature, wrong pairing ID, wrong code, expiry, clock regression, epoch change or cancel ends the ceremony. Only one ceremony can run per authority. Actions other than `enroll` go to an injected delegate, and are denied by default.
- **Time.** Pairing TTL is at most 300000 ms. It is enforced with both the store's persisted wall-clock high-water (`fence`) and a monotonic deadline. Enrollment lifetime is at most 90 days (`MAX_ENROLLMENT_MS`). Data routes only. `/v1/bootstrap` and `/v1/sync` are required because iOS `verified()` requires them. Execution routes are refused.
- **No secrets in the exchange.** All three messages are public. The device private key never leaves the device, and the installation key never leaves the host. Separate domain literals (`COCO-PAIRING-*-V1`) stop pairing signatures from being confused with `COCO-PERSONALIZATION-*` request or response signatures.

### Host integration

```python
authority = LocalPairingAuthority(delegate=<installed verifier for rotate/revoke/source_*>)  # None = deny
store = ScopeStore(root, identity, installation_key, verify_binding=<verified profile binding>,
                   verify_local=authority.verify_local, invalidate=<publication invalidator>)
ceremony = PairingCeremony.begin(store, authority, endpoint="https://<host>[:port]/api/plugins/coco-personalization",
                                 hermes_profile="<selected Hermes profile>", routes=["/v1/bootstrap", "/v1/sync"],
                                 enrollment_lifetime_ms=<= 90 days)
interactive_pair(ceremony, tty_in, tty_out, show=<render QR + text>)  # both streams must be TTYs
```

`interactive_pair` refuses any stream that is not a TTY. That is a guard against scripted approval, not proof that the operator is the administrator. The installed command must also run as the OS user that owns the 0700 scope directory, inside the verified selected profile.

## Exact exchange

Encoding rules: JSON objects with exactly the listed keys, no duplicate keys, no floats, `version` is the integer 1, and each message is at most 4096 bytes. Base64url is unpadded and canonical. Timestamps are UTC RFC 3339 with milliseconds (`2026-12-18T12:00:00.000Z`). Each transcript is UTF-8, joined with LF, with a final LF. `digest` means the lowercase hex SHA-256 of the exact invitation transcript bytes.

### 1. Invitation (host to device, QR scanned from the administrator's screen)

```json
{"kind":"coco_pairing_invitation","version":1,"pairing_id":"<32 lowercase hex>","challenge":"<b64url 32 bytes>",
 "installation_id":"<id>","principal_id":"<id>","profile_id":"<id>","scope_id":"<id>","authorization_epoch":1,
 "installation_public_key":"<b64url 32 bytes>","hermes_profile":"<id>","endpoint":"https://host:port/api/plugins/coco-personalization",
 "routes":["/v1/bootstrap","/v1/sync"],"issued_at":"<stamp>","expires_at":"<stamp, <= issued+5 min>",
 "enrollment_expires_at":"<stamp, <= issued+90 days>","signature":"<b64url 64 bytes>"}
```

`routes` is sorted ascending by bytes. `signature` is the installation key's signature over:

```
COCO-PAIRING-INVITATION-V1
<pairing_id>
<challenge>
<installation_id>
<principal_id>
<profile_id>
<scope_id>
<authorization_epoch as decimal>
<installation_public_key>
<hermes_profile>
<endpoint>
<routes joined with ",">
<issued_at>
<expires_at>
<enrollment_expires_at>
```

Device checks, all required before generating a key:
- The kind, version and key set match exactly.
- The signature verifies with the embedded `installation_public_key`, and that key came from this camera scan only. Never accept it from the network, a paste or an earlier connection.
- `hermes_profile` equals the current `CocoSettingsScope.profile`.
- `endpoint` is https and its scheme, host and port equal the current `StoredHermesServer.address`. These are the same rules as `PersonalizationEnrollmentRecord.verified`.
- Every ID passes `PersonalizationWire.validID`.
- `routes` is a subset of `dataRoutes` and contains bootstrap and sync.
- `enrollment_expires_at` is in the future and at most 90 days away.
- `installation_public_key` differs from any device key.

### 2. Response (device to host, any untrusted channel such as paste or AirDrop)

The device generates a new `Curve25519.Signing.PrivateKey`, never reusing an older one. It sends:

```json
{"kind":"coco_pairing_response","version":1,"pairing_id":"<from invitation>",
 "device_public_key":"<b64url 32 bytes>","signature":"<b64url 64 bytes>"}
```

The signature is made with the device key over:

```
COCO-PAIRING-PROOF-V1
<digest>
<device_public_key>
```

The device then shows the comparison code. Take SHA-256 of `COCO-PAIRING-SAS-V1\n<digest>\n<device_public_key>\n`, read the first 8 bytes as a big-endian UInt64 and shift it right by 4 to get 60 bits. Write those as 12 characters of the Crockford alphabet `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, most significant first, displayed as `XXXX-XXXX-XXXX`. The host accepts lowercase, spaces or hyphens, and O/I/L for 0/1/1.

The host shows the administrator the device fingerprint (first 16 hex characters of SHA-256 of the raw device key), profile, scope, endpoint, routes and expiry, then asks for the code. The host does not show the code.

### 3. Receipt (host to device, QR or paste; integrity comes from the pinned key)

```json
{"enrollment_id":"<id>","kind":"coco_pairing_receipt","pairing_id":"<from invitation>","signature":"<b64url 64 bytes>","version":1}
```

The signature is made with the installation key over:

```
COCO-PAIRING-RECEIPT-V1
<digest>
<device_public_key>
<enrollment_id>
```

### 4. iOS Keychain write (only after the receipt verifies with the pinned key)

Until the receipt verifies, the device holds its pending private key in memory only, and discards it on any failure, cancel or expiry. After verification, write two items in this order, both this-device-only and never synchronized:

1. `PersonalizationKeychainEnrollments.deviceKeyName(enrollment_id)`: the base64url 32-byte raw private key.
2. `PersonalizationKeychainEnrollments.recordKey(server:profile:)`: the JSON of `PersonalizationEnrollmentRecord`:

| Record field | Source |
| --- | --- |
| `version` | 1 |
| `serverInstallID`, `serverAddress` | the current `StoredHermesServer` (client-only, not supplied by the host) |
| `hermesProfile` | invitation `hermes_profile` (already checked to equal the scope profile) |
| `endpoint`, `installationID`, `principalID`, `profileID`, `scopeID`, `installationPublicKey`, `routes` | invitation |
| `enrollmentID` | receipt `enrollment_id` |
| `devicePublicKey` | the device's own public key |
| `expiresAt` | invitation `enrollment_expires_at` |

Then call `PersonalizationSyncCoordinator.invalidateEnrollments()`. Before trusting any data, the first signed `/v1/bootstrap` must pass `verifyResponse` against the pinned `installationPublicKey`, over the existing TLS connection to the same origin. That closes the ADR's "proof of possession plus TLS origin" requirement for the host identity.

## Limits

- The challenge lives in process memory. A crash loses it, and the ceremony restarts.
- An epoch change between invitation and approval denies the ceremony. Start it again.
- A device key is never reused. Rotation is a new pairing.

## Settings → Devices: single-scan iPhone enrollment

An already signed-in iPhone scans one invitation from its own Mac. Coco sends the invitation and possession proof in the existing HTTPS dashboard session, verifies the receipt and saves the pairing. No comparison code, clipboard transfer or second scan. Devices uses its existing grouped row to show “iPhone paired” only when the current dashboard and profile have an unexpired local enrollment and a matching Keychain signing key. It refreshes when the pairing sheet closes, connection scope changes or the app becomes active; the label does not claim that Feed or Ideas have synced. Tapping the paired row still allows replacement. A signed-out phone opens the existing dashboard sign-in form before scanning. A session rejected during redemption returns to sign-in; Coco does not automatically retry the mutation or keep the pending key.

The local administrator generates this QR with `scripts/hermes-python -m hermes_cli.coco_admin invite-iphone` in a trusted TTY. The command uses the selected host-side Basic subject/profile and the exact `dashboard.public_url` HTTPS origin (no path prefix). It prints the QR and exits; neither a waiting terminal nor a new listener participates. The offline `coco_admin pair` ceremony is unchanged and remains a separate admin flow. Its QR cannot authorize dashboard enrollment, even if relabeled.

### Wire contract and admission

An iPhone invitation has the same fields as the offline invitation, with kind `coco_dashboard_pairing_invitation`. Its installation-key signature uses the same transcript fields and LF rules, with the first line replaced by `COCO-DASHBOARD-PAIRING-INVITATION-V1`. The client checks the QR signature, expected installation ID, origin, selected profile, exact read routes and lifetime before key generation. It refuses to replace an existing, different pin.

```
POST /api/coco/device-enroll
Content-Type: application/json
{"version":1,"invitation":"<exact scanned JSON>","response":"<coco_pairing_response JSON>"}
200 {"kind":"coco_pairing_receipt","version":1,"pairing_id":"…","enrollment_id":"…","signature":"…"}
```

The enclosing JSON and both messages have exact key sets, canonical encodings, and no duplicate keys. The route caps the streamed envelope at 4096 bytes before extending the body buffer. The possession proof covers the scan's exact signed transcript digest and the fresh device key. The host checks both signatures against the selected installation key and submitted device key, not caller-provided identity. Only `/v1/bootstrap` and `/v1/sync` are granted.

The route requires a real middleware-verified dashboard Basic session, the host-scoped Secure cookie, the configured HTTPS host and exact subject tuple (`provider`, `issuer`, `org_id`, `user_id`). Browser-origin metadata, mixed credentials, loopback/session tokens, native execution identities and bearer-only auth cannot enroll. Route-local admission does not call `_require_token`, whose authority is intentionally broader. The trusted configuration, profile resolver, exact scope/epoch, device key, routes, expiry and session lifetime are rechecked in the enrollment path; the write transaction atomically consumes the pairing ID in a replay table. Even the first enrollment, which does not advance the epoch, prevents reuse after reopening. Failure rolls back both the new grant and the reservation. Responses are `no-store, private`, including outer authentication refusals. Cookie parsing accepts the ordinary quoting emitted for padded Basic tokens only by comparing the unquoted value to the same verified access token; the signed-read proof and replay checks remain mandatory.

The signed response contains only the existing receipt fields. Coco verifies it with the key and digest from the original scan, and the same fresh device key; the receipt cannot supply or override enrollment metadata. A changed scope, cancellation, backgrounding, expiry or invalid receipt prevents the scoped Keychain commit. Keychain failure after the host has committed can leave an unused enrollment on the host. A fresh invitation is needed for retry; never accept an unverified receipt to recover it.

### Transport

TLS ends at your HTTPS proxy (for example Tailscale Serve), which forwards to the dashboard on
loopback. The host uses the scheme set by that trusted proxy, never a raw forwarded header. A plain
HTTP listener cannot pair.
