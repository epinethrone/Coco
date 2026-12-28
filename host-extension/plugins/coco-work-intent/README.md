# Coco Work Intent Plugin (`coco-work-intent`)

A small Hermes Agent plugin (`manifest_version: 2`, no dependencies, no core patches, no auxiliary
model calls) that gives the Coco app an agent-authored goal
title, a short live phase, and, when the work ends, a one-line past-tense result plus a short
first-person summary. Everything comes from words the agent writes in its own turn.

## How it works

| Piece | Hermes surface | What it does |
|---|---|---|
| `declare_work_intent` tool | `ctx.register_tool` | The agent calls it in the same batch as its first real tool call (`title`, `phase`), then beside later tool calls with only `phase`. Optional `outcome`/`result`/`summary` when the agent already knows how the work ended. Returns `{"ok": true}` or a short error the model can act on. |
| System prompt section | `ctx.register_system_prompt_section` | Frozen into each new session prompt (cached). Says when to call the tool, gives the exact `tool_call` bridge form, and asks the agent to open its final reply with one past-tense sentence. |
| `on_tool_start` hook | carries `turn_id` and `tool_call_id` | Applies the call and emits the frame (the tool handler gets neither id from Hermes, so it only reports the hook's outcome). Counts real tools used in the turn. |
| `post_tool_call` hook | `status` | Counts real tools that ended with `status: "error"`. |
| `pre_llm_call` hook | once per turn | Records the turn id and, in memory only, the user's words so a title that just repeats them is refused. Injects nothing. |
| `post_llm_call` hook | once per uninterrupted turn with a reply | Emits the `ended` frame for a turn that declared work. If the agent sent no explicit result, takes the result (and summary) from the opening of its own visible final reply when that opening is a short past-tense sentence. |

On Hermes v1.1.1 plugin tools are deferred behind `tool_search`/`tool_call`, so the model normally
reaches `declare_work_intent` through `tool_call`. Hermes also routes a direct call by the real name
through the bridge. Both paths fire `on_tool_start` with the real tool name.

## Event contract (`contract: 2`)

Wire event type: `plugin.coco-work-intent.work.intent`, sent with `ctx.emit_to_session` to the
viewers of the working session only. The host envelope carries `session_id`, `seq`, `replay_epoch`,
`authority_epoch`, `execution_generation` and `admission_id`; the same `admission_id` is on that
turn's `message.start`/`message.complete`, so match by envelope execution.

Fields present on every frame (unchanged from contract 1, so older clients keep working):

| Field | Type | Meaning |
|---|---|---|
| `work_id` | string | Stable key for the work item: the agent turn id unless the agent passed `work_id`. |
| `title` | string | Goal title, 3-80 chars, fixed for the turn (first valid title wins). |
| `plan` | array | `{id, text, status}` items, possibly empty. |
| `plan_revision` | int | Increases by one per frame within the work item. |
| `source` | string | `"plugin.work_intent"`. |
| `phase` | string, optional | Live phase, at most 6 words / 48 chars, numbering stripped. Absent on `ended`. |

Fields added in contract 2:

| Field | Type | On | Meaning |
|---|---|---|---|
| `contract` | int | all | `2`. |
| `stage` | string | all | `"started"` (first declaration), `"progress"` (later change), `"ended"` (turn finished with a reply). |
| `agent_turn_id` | string | all | Hermes' internal turn id (`agent._current_turn_id`). It is NOT `message.start.payload.turn_id`. |
| `tool_call_id` | string | started/progress | The call that produced the frame. |
| `outcome` | `"done"`, `"partial"`, `"failed"` | when the agent stated it | Only ever the agent's own claim; the plugin never infers success. |
| `result` | string | ended (or with outcome) | One plain past-tense line, max 120 chars. |
| `result_source` | `"agent"` or `"reply_lead"` | with `result` | Tool argument, or first sentence of the agent's visible final reply. |
| `summary` | string | ended (or with outcome) | Up to two sentences, max 320 chars. |
| `summary_source` | `"agent"` or `"reply_lead"` | with `summary` | As above. |
| `turn_status` | `"replied"` | ended | The turn ended normally with a reply. Interrupted turns get no `ended` frame. |
| `tools_used` | int | ended | Real tools started in the turn (bridge tools and this tool excluded). |
| `tools_failed` | int | ended | Real tools whose `post_tool_call` status was `error`. |
| `chat_only` | `true` | ended | The agent declared work but used no real tool: treat it as chat and drop the entry. |

Removed: `turn_id`. Contract 1 put the agent turn id there, but on v1.1.1 that never equals
`message.start.payload.turn_id`, which made the client's turn-id matching fail. The value now
travels as `agent_turn_id`.

What the plugin never sends: the user's message, tool arguments or output, reasoning, file
contents, or any text the agent did not write for the user.

## Client rules

- Hide `tool.start`/`tool.complete` rows whose name (or bridged inner name) is `declare_work_intent`.
- Authoritative completion is the host's `message.complete` (`status`, `outcome`). `ended` adds the
  agent's words; it does not by itself mean success. An interrupted or failed turn has no `ended`.
- Without `result`, fall back to the client's own wording; never present the title as a result.

## Task list

A second prompt section, `coco_task_list`, covers the whole life of Hermes's own `todo_list`: made
beside the first real tool call when a request holds three or more things, ticked off as results
arrive, dropped items kept as `cancelled` with the reason, nothing left open before the reply. It
adds no tool and no list of its own. Questions and single fixes get no list. Hermes defers
`todo_list` by default, so without this section the agent almost never made one.

Two wordings matter: a worked `tool_call` example made models use the bridge for a directly listed
`todo_list` (rejected), and leaving `content` out of a merge fails validation through the bridge.

The app shows the full list while work runs; once it ends, only items not ticked off stay.

## Installation

Copy or symlink this folder to `<HERMES_HOME>/plugins/coco-work-intent` and add
`coco-work-intent` to `plugins.enabled` (plugins are opt-in): `hermes plugins enable
coco-work-intent`. The system prompt section reaches new sessions only.

## Testing

```bash
python -m pytest host-extension/test_work_intent_plugin.py
```
