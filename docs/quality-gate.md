# Quality gate

What must hold before a change to the app is accepted, and how to check it.

## Authority

- The installed Hermes host is the protocol authority.
- The accepted app design is the visual and interaction reference. The 81% sidebar width, the 70 pt
  release threshold, the footer, the gestures and the avatar movement are Coco's own rules.
- Apple's [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/),
  [accessibility audits](https://developer.apple.com/documentation/accessibility/performing-accessibility-audits-for-your-app)
  and the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/)
  govern behaviour, accessibility and code clarity.

Change an accepted choice by an explicit design decision with new evidence, never by weakening the gate.

## What is checked

| Contract | Rule |
|---|---|
| UI-EDGE-01/02 | Native `safeAreaBar` with a soft scroll edge, no tinted rectangle. The empty footer must match the canvas in both appearances. |
| UI-PAN-01 to 04 | The sidebar keeps its stationary dismissal recognizer and original opening path. |
| TEST-FIXTURE-01 | A fixture drives real root state, and geometry is asserted before a screenshot. |
| UI-HEADER-01 | The avatar starts hidden before asynchronous work. |
| MEDIA-MEM-01/02 | Image cache ceiling 64 MiB, recoverable images 8 to 24 MiB, no entry above half that budget. |
| PERF-STREAM-01 | No global stream tick; scroll-follow tests are required. |
| SOURCE-01 to 03 | Every app source file is in the Xcode project, and nothing obsolete is. |
| Profile design | `scripts/test_profile_design.py` keeps all profile tabs on one shell. |
| Results | Every required test must have run and passed. Missing, skipped or expected-failure results block, except the named socket tests. |

`scripts/quality-contract.json` lists the required tests, allowed skips and tolerances (12/255 per
colour channel, three points of geometry). Those numbers are candidate thresholds: they reject a
known grey footer and an incorrect displacement, not every pixel difference. Approve or revise a
threshold only against rendered reference evidence with the user, never because a failing build
needs to turn green. The source rules are narrow lexical checks for known faults, not SwiftLint, a
compiler or an exhaustive accessibility review. They are not a substitute for looking at the screen.

## Run it

Without Xcode, in seconds:

```sh
python3 scripts/verify_hermes.py --static-only
```

The full gate needs a **disposable** simulator, never one with private chats or credentials. Create
and boot a disposable simulator first and supply its uppercase UUID; `verify_hermes.py` uses the
specified simulator and does not create or delete it. Delete the disposable simulator after the run.
The separate `scripts/validate_ios.py` runner creates and deletes its own simulator; do not assume
that behavior applies to `verify_hermes.py`:

```sh
xcrun simctl list devices available
python3 scripts/verify_hermes.py \
  --destination 'platform=iOS Simulator,id=REPLACE_WITH_SIMULATOR_UDID' \
  --self-test --result-dir build/quality
```

It records the source fingerprint, command, exit status and test inventory, and rejects source changes
made during the run. The socket tests are opt-in, because they change the simulator's Keychain and
need the local fixture server.

To compare the protected tests, contract and project against a reviewed commit, run the script from
that commit and pass `--trusted-ref <commit>`.

## Protect the gate itself

The gate guards a reviewed test and contract baseline, so a green run from an unreviewed draft is
not proof of anything. Pin the reviewed commit outside the repository, then run the script from that
commit:

```sh
APPROVED=REPLACE_WITH_USER_APPROVED_COMMIT_HASH
TRUSTED=$(mktemp -d)
git show "$APPROVED:scripts/verify_hermes.py" > "$TRUSTED/verify_hermes.py"
git show "$APPROVED:scripts/quality-contract.json" > "$TRUSTED/quality-contract.json"
python3 "$TRUSTED/verify_hermes.py" --root "$PWD" --trusted-ref "$APPROVED" \
  --destination 'platform=iOS Simulator,id=REPLACE_WITH_SIMULATOR_UDID' --self-test
```

`--trusted-ref` compares the protected tests, scheme, gate, instructions and contract against that
commit and fails when they differ. Test improvements are allowed, but they must be reviewed and then
explicitly re-pinned. A draft that changes protected files will therefore report a red trusted ref;
that is expected for unreviewed work. Record it, do not lower or delete the check, and do not bypass
it. If the hashes differ, stop and ask for a fresh review rather than forcing the change.

A local Git gate is a guardrail against accidental regressions, not a sandbox against an agent with
unrestricted filesystem access. Run it from a user-controlled copy, and enforce it in CI or
independent review when available. A passing static or simulator run is not physical-device
acceptance.

## Source handoff

For a source handoff, produce a patch archive with original and corrected SHA-256 manifests. Check
the original changed-file hashes, run `git apply --check`, apply once, then verify the corrected
hashes. Preserve Git history and unrelated worktree changes; never overwrite the entire local
checkout. If any hash differs, stop and request a fresh source export rather than forcing a patch.

Exclude secrets and local IDE data from an export, and review one for credentials before sharing it.
A patch does not change the installed app until a local build is made.

## What the static checks do not establish

The static rules and portable tests check text contracts and pure policy, not a running app. They do
not establish that the app builds, that a simulator run passes, that accessibility audits are clean,
that a screenshot sampler sees the right frame, that a structured test result has the expected
identifiers, or that the host behaves correctly. Those need a build, a disposable simulator, a real
device or a live host, each with its own evidence. A gate failure must be investigated, not
suppressed.

## Only a device can show

Record the revision, the scenario and the evidence for each. A passing simulator run does not cover them.

- Sidebar drag: pauses, reversals, re-grabbing while it settles.
- Avatar entrance on cold launch and on quick chat switches.
- Streaming: text stays inside its bubble, haptics feel in step, and nothing replays on return.
- A chat open on phone and desktop at once: order, no duplicate echo, scroll position kept.
- Model picker with a slow or unreachable host.
- VoiceOver, Dynamic Type, Increase Contrast, Reduce Transparency and Reduce Motion.
- Microphone and dictation.
- Memory and hitches in long chats, measured with Instruments in a Release build.
- Desktop compaction: build the debug app, open one disposable conversation on both clients, collect
  the metadata-only compaction trace, and determine whether a missing event, an admission problem or
  a premature reset caused the behaviour. Do not infer delivery from synthetic status events.
- Profile and Activity narration: check planning, tool calls and writing within one active turn. The
  profile header keeps the stationary keyboard and "is responding" while the chat pill carries the
  narration. Test rapid and parallel calls, failure, pause, replay, cold restore and an unrelated
  chat, with narration available and unavailable.
- Chat lifecycle: long multiline sends with keyboard dismissal, streaming, scrolling away and back,
  background completion, switching and restore, repeated host frames, stop and approval isolation,
  and genuine disconnect. Check for overlapping rows, duplicate answers, lost drafts, falsely
  successful activity and cross-session leakage.
- Desktop transcript parity: send from each side while the other is attached, idle, replying and
  reading older messages; verify order, stable row IDs, no duplicated echo and preserved scroll
  position, in both directions.
- Commentary admission: record slow and fast tool boundaries with a real host, including long
  unmarked interim text. Check the earliest frames; interim text and private reasoning must not
  flash. The short lookahead is a mitigation only. If it still flashes, capture boundary metadata
  and fix the host contract rather than hiding answers or raising an arbitrary timer.
- Attachments: same-path images and files across conversations, profiles and servers, delayed results
  after a switch, echoed previews, retry and cold restore, plus memory with many large images. Cache
  limits are advisory, not a process cap.
- Test mutation on the Apple SDK: in a disposable copy only, restore a known faulty implementation
  and run the rendered checks independently, confirming they fail for the intended reason while
  clean source passes. Never run mutation experiments in the real checkout or ship mutant builds.
- Accessibility details: VoiceOver labels and actions, Dynamic Type at accessibility sizes, Increase
  Contrast, Reduce Transparency and Reduce Motion in both appearances; native audits do not cover
  all of these.
- Performance: measure the same sanitized long-chat scenario on the same device, OS, Release
  configuration and equivalent fixture with Instruments, comparing local send echo with host
  response and measuring memory after repeated navigation and avatar transitions. Establish budgets
  from real traces before adding thresholds, and make no arbitrary improvement claims.