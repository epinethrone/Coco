# Activity replay rig

Replays recorded, host-shaped gateway frames through the production Activity
path and logs every visible change, then measures a baseline.

Path exercised (unmodified app code): `HermesChat.submit` -> `HermesChat.handleEvent`
-> `PresenceStore` (applyActivity, liveStep, activities, presentation) ->
`ActivityNarrationEngine` installed exactly as `RootView` installs it
(`ActivityNarrationRuntime.installIfNeeded`, default refinement interval, the
production `OnDeviceWorkNarrationWriter` unless `COCO_REPLAY_WRITER=silent`).
Only the socket is replaced (`ReplayGateway`).

## Files
- `HermesTests/ActivityReplay/ActivityReplayRig.swift` - runner, ~120 Hz sampler, metrics. Builds into HermesTests and into the CLI fallback.
- `HermesTests/ActivityReplay/ActivityReplayRigTests.swift` - the real-app test; renders the chat header pill (TopChrome), the Activity list (ProfileView), Activity detail and a step detail to PNG, light and dark, with `drawHierarchy` in a window of the test host app.
- `convert_sessions.py` - state.db (read-only URI) or `sqlite3 -json` export or a host capture -> `<name>.session.json`.
- `fixtures/make_invented_fixture.py`, `fixtures/invented-sessions.json` - 10 invented sessions (no private data).
- `run_app.sh` - real iOS app on this Mac (Designed for iPad). `run_cli.sh` + `cli/` - macOS fallback (not the app, see below).

## Run
```
# 1. Convert (real sessions are private: output only under .private/)
python3 qa/activity-replay/convert_sessions.py --db "file:$HOME/.hermes/state.db?mode=ro" \
  --since 2026-12-20 --source local --list
python3 qa/activity-replay/convert_sessions.py --db 'file:...?mode=ro' --ids <id> <id> ... \
  --max-turns 3 --out .private/replay/in
# 2a. Real app (needs the app allowed once in System Settings > Privacy & Security)
qa/activity-replay/run_app.sh <in dir> <out dir>
# 2b. Fallback
qa/activity-replay/run_cli.sh <in dir> <out dir>
```
Output per session: `<name>.log.txt` (timestamped PILL, PILL-SEEN, AVATAR, ROW+, TITLE,
SUBTITLE, STATUS, DETAIL, STEPS, FRAME lines), `<name>.final.txt` (final rows, detail
summary, each step's title/result/action/bullets/meta), plus `baseline.md` and `metrics.json`.

Env: `COCO_REPLAY_MAX_GAP_MS` (default 8000, longer real gaps are capped),
`COCO_REPLAY_TIME_SCALE` (1), `COCO_REPLAY_SETTLE_MS` (3000), `COCO_REPLAY_WRITER`
(`production`|`silent`), `COCO_REPLAY_ONLY`, `COCO_REPLAY_RENDER` (`first`|`all`|`none`|names).

## Metrics
- title/subtitle replacements: changes of a visible row's title/subtitle after its first non-empty value (C3).
- pill changes: visible pill text changes inside open turns, after the modeled StatusGlass queue.
- false idles: the pill string TopChrome receives goes empty inside an open turn (submit .. message.complete) (C6). avatar stops: video leaves `Work` inside an open turn.
- generic pill share: time share of the visible pill on generic words (Thinking, Running command, Using tool, ...) (C4).
- shortest dwell: shortest time a visible pill text stayed before the next non-empty text (C5).
- worst step lines: step title/result matching exit-code, millisecond or raw count/JSON patterns (C11/C18).

## What is a model, not the app
- `PILL-SEEN` reproduces StatusGlass's private queue from its source with the production
  `StatusPillPresentation` constants. Rendered PNGs are the only view evidence.
- The converter cannot recover subagent.* progress, tool.progress, approvals, todo.updated or
  token streaming from state.db; tool.complete lands at the tool row's timestamp; a turn with no
  stored final answer is replayed as stopped by the user (inference).
- `is_error` is set only when the tool result carries an error object (inference); exit codes are
  left in the result for the client to read, as in the real host capture.

## Fallback (`run_cli.sh`)
Compiles the unmodified Foundation-only app sources for macOS with: a `UIKit` module that
re-exports SwiftUI/AppKit, model types copied verbatim from SwiftUI files at build time
(`cli/extract_decls.py`), stand-ins in `cli/Shims.swift` for attachment/idea/goal/feed/notification
helpers, and three Library/data-control backend files excluded. No views, no rendering, no app
lifecycle, no UIKit; `CFFIXED_USER_HOME` keeps its writes out of the real home.
