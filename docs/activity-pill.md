# Chat status pill: rules and numbers

Scope: the status line under the avatar in chat (`HermesChat.currentStatusLine`,
`LiveStatus`, `StatusGlass` in `Chrome.swift`). Activity rows and the detail sheet
are not covered here.

## One shared phrase

`LiveStatus.pillOperation(for:)` turns the running call into the line. The live
path, the line rebuilt on returning to a chat or attaching to a run another client
started, and the replay rig all reach it through `currentStatusLine`, so they
cannot drift.

- Names the object: "Reading GOAL.md", "Looking up Copilot Pro trial",
  "Searching iCloud mail for garden invoice", "Checking pull requests",
  "Checking containers remotely", "Running merge.sh".
- Commands are read for their purpose, never echoed: the first meaningful step of
  a compound command, quote-aware, redirections and heredoc bodies removed, quick
  identity checks (`hostname`, `whoami`, `mkdir`) skipped. An ssh call names the
  remote work, with the host alias when it is a plain name and "remotely" for an
  address.
- Only a file's last name is shown, and never a name that looks like a secret
  (`.env`, keys, credentials, `.ssh`). Queries pass the existing redaction and
  must be plain words. File names are never cut; queries are cut at a word, keep
  at least two words, and drop a dangling "for"/"the". No ellipsis.
- Connectors and the v1.1.1 `tool_call` bridge read as plain words: the bridged
  call's own name and arguments are used. A mechanical "app · action" label is
  rewritten when one side is an action word, otherwise dropped.
- `declare_work_intent` is hidden, direct, plugin-named or bridged.
- Each phrase says whether it is specific (from evidence about this call) or a
  fallback that names only the kind of tool ("Running a command", "Running a
  Python script", a regular expression's first alternative).

Width: 38 characters, inside a 246 pt text cap (a 274 pt bubble on a 402 pt screen, less 2 x 14 pt padding).

## Which line wins

1. Waiting for your answer, Stopping, compaction: at once, never held.
2. A running call. The agent's phase (plugin contract 2, `work.hostPhase`, only
   while the work runs) stands over it until the agent writes the next one. The one
   exception: a phase not rewritten for 20 s (`HermesChat.phaseStale`) gives way
   to a later, clearly named call. A fallback phrase is replaced by the on-device
   narration or the record's specific title, never by a stock plan word.
   Calls that start within 1 s of each other (`HermesChat.batchWindow`) while the
   first is open are one piece of work and get one line, the first call's.
3. A call the record knows is open (restored from the host's replay) before any
   live tool event.
4. The reply being written: "is responding".
5. The agent's phase in a pause.
6. Children working, then a plan objective (kept because existing tests pin it),
   then the held operation line, then "Thinking".

## Pauses inside a turn

After the last open call of a batch finishes, the pill keeps that call's line
("Reading GOAL.md") until the next call, the reply, or 12 s
(`HermesChat.operationHold`), then "Thinking". Bookkeeping that ends a batch (a
plan update, tool discovery, a skill load) does not take the line over from the
call that did the work.

This is a small deliberate looseness: for those seconds the line names work that
has just returned. An intermediate version said "Reviewing the output" instead.
It was rejected because it carries no more information than "Thinking" and changed
the line twice per call.

Cadence: Coco keeps a 1.4 s minimum per specific
line and 1.6 s generic settle (`StatusHold`, pinned by tests). The calmer pace
comes from one line per operation and from the agent's phase spanning several calls.

## Ending and stuck states

A `running: false` is judged against the turn's phase before that frame is reduced
into the record. Real hosts send it before `message.start`, never mid-turn. If one
arrives while the turn runs, the pill keeps working and a 5 s check
(`HermesChat.endConfirmGrace`) ends the run unless another frame of the turn
arrives. A lost `message.complete` therefore clears within about 5 s. Disconnects
end the run at once as before.

## StatusGlass

One animated fraction drives the glass width, height and the text, so the bubble
and its text resize together. A change to empty now uses the same fraction (the bubble shrinks
with its fading text) instead of vanishing, and still starts at once
(`StatusPillPresentation.shrinksToEmpty`). Reduce Motion snaps every change. No
WorkingDots; the profile header keeps "is responding".
