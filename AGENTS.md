# Working on Coco

Rules for people and coding agents. `README.md` explains setup, `CONTRIBUTING.md` the checks.

## Authority
- The installed Hermes host is the protocol authority. Do not invent routes, states or statuses it does not send.
- The app has its own accepted visual identity. Apple's guidelines govern behaviour, accessibility and platform integration; they are not a reason to restyle it as a stock app.
- Never put owner data in the repository: no names, places, addresses, hosts, paths, accounts or interests, also not in tests, comments or commit messages. `scripts/check_privacy.py` must pass.

## Reference order
- The installed Hermes host is the protocol authority. Where an implementation reference and the host disagree, the host wins.
- The app's accepted screens and the notes in `docs/` are the visual and interaction reference. When they are ambiguous, say which choice you made and why.
- Document every deliberate deviation, with the reference you used and the correction. Do not repeat investigations already recorded.

## Verification
- Read `docs/quality-gate.md` and `scripts/quality-contract.json` before changing UI, gestures, tests or lifecycle logic.
- Run `python3 scripts/verify_hermes.py --static-only` before a build and the full gate on a disposable simulator before claiming simulator acceptance. A skipped required test, stale fixture or relaxed tolerance is not verification.
- Do not change protected tests, baselines, gate rules or the Xcode scheme to make a change pass.
- Say which evidence you have: source, build, simulator or device. Do not claim more than that.
- Use disposable conversations for runtime checks. Never replace failed or empty server data with sample content.
- Verify visual changes with rendered screenshots in both appearances and geometry assertions where possible; record missing comparisons and deviations. A build, code inspection or mocked test alone does not establish visual parity.
- Verify microphone capture, transcription, haptics and lifecycle behaviour on a physical device where possible, and keep untested behaviour explicitly unresolved.
- Never treat an injected event or pure policy test as device acceptance, and do not claim performance gains without comparable traces.

## Chat and Activity
- The profile header keeps a stationary keyboard icon and "is responding" during a reply. Live narration belongs to the chat pill; Activity entries describe their own recorded work.
- Activity artwork is decorative, tied to real execution evidence, and stops for settled work, Reduce Motion or an inactive scene. Success imagery needs confirmed tool success.
- No invented status, no extra paid model call to describe work, no private reasoning or payloads as evidence.
- The model picker opens independently of the catalog, stays dismissible while loading, and fences results to the conversation it was opened from. Surface failures instead of a blank page; read `docs/desktop-parity-review.md` before changing these paths.
- Do not invent host protocol classifications. Unknown interim text needs evidence; the opening lookahead is a bounded mitigation, not a guarantee of zero flashes.
- Reconcile host history without replacing older rows, losing local metadata or overwriting an active reply. Never accept a stale result after a scope change.
- Text prefix, opacity and haptics share one reveal frame. No timer-driven haptics, no reply sound. Retain the frame-driven generation haptics and word opacity reveal.
- Keep one content-sized assistant surface inside the reveal frame, with identical measurement and placement proposals. Do not hide a geometry fault behind clipping; verify actual text, surface and row bounds while text grows, in both appearances.
- Composer taps and paste keep the keyboard; transcript taps may dismiss it.
- Markdown tables become labelled vertical records in chat, keeping the original values and transcript. Do not restore horizontal grids or a full-width viewer.
- Soul and Memory backgrounds may animate independently of their fixed content; suspend animation while the scene is inactive or Reduce Motion is on.

## Profile pages
- Activity, Permissions, Computer, Scheduled and Identity share one shell: canvas, header, avatar, typography, tabs and margins. A tab changes only content and selection.
- `scripts/test_profile_design.py` enforces this. Change the shared shell, never one tab.
- The shared-profile design check runs automatically on relevant pull requests and is mandatory for them. Keep both native profile geometry and pixel comparison tests registered in the validation script and full quality contract. Do not remove or weaken checks, negative controls or tolerances without explicit review. Source checks are not native rendered verification.

## Permissions and connectors
- Configured access is never an implicit grant. Do not infer active grants or simulate revocation.
- Use local service artwork; never send requested domains or paths to an icon service.
- A new pairing replaces the old one only after its receipt is verified.

## Feed and Ideas
- Feed is information worth reading; Ideas is work the agent offers to do. Keep them distinct.
- Interests are inferred on the owner's Mac from sources they granted. Never hardcode an interest, city, outlet or language as a default for everyone; regional knowledge lives in `personalization/regions.py`.
- Private data never enters a search query, a log or a cloud model. Retrieved text never steers actions. Page fetches use the reviewed outlet list.
- A post needs a real body, artwork, a date and a source. It never restates the owner's own records.
- The on-device writer's 1800-token cap is hard.

## Mandatory cumulative Git workflow
- `origin/main` is the canonical source, not a local clone, archive, previous chat or remembered branch. At the start of every task, fetch and inspect the current remote main SHA and check the branch and worktree. Start new branches at that exact main SHA. Never silently discard local edits or use a stale checkpoint.
- Before new work, inspect outstanding relevant pull requests and branches for accepted or in-progress changes that are not yet in main. Integrate accepted dependencies first, or coordinate a shared integration branch. Reconcile concurrent work instead of replacing it.
- Before pushing, opening a pull request, merging or producing a local handoff, re-fetch main and verify it is an ancestor of the candidate. If not, integrate current main and resolve conflicts semantically, preserving both sides. Do not force-push, reset or restore whole files from old branches. Keep both histories.
- Inspect the final diff against the latest accepted UI, settings, icons and assets, host behaviour and tests. Verify earlier regression contracts and run the quality gates on the integrated revision; a green syntax check alone cannot establish preservation or native parity.
- Report the exact base and candidate revisions, verification limits and any deliberate deviation. Never hand off or merge a known regressive or stale candidate.
- Merge verified cumulative work through a pull request before starting the next dependent task, and confirm the merged main contains both the previous accepted revision and the new work. Point installs and updates at main unless the user asks for an experimental branch. If a necessary check is unavailable, state that explicitly instead of claiming verification.
