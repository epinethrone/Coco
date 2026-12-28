# Chat and Activity — first fidelity increment

This note explains how the chat pill, the profile header and Activity divide the job of showing work.

## Reference and limits

The installed Hermes host is the authority for execution and protocol. The app's accepted screens are the authority for appearance.

The profile header keeps a stationary keyboard icon and **is responding** while a response is active, even during tool use. The changing operation sentence appears in the chat pill, not in that header. The Activity list has its own descriptions of recorded work; these are not the profile's live status. Do not add the working-dots glyph to the chat header or rename the response label.

Official engineering references: [Apple HIG Motion](https://developer.apple.com/design/human-interface-guidelines/motion), [Progress indicators](https://developer.apple.com/design/human-interface-guidelines/progress-indicators), [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility), [TimelineView](https://developer.apple.com/documentation/swiftui/timelineview), [SwiftUI performance analysis](https://developer.apple.com/documentation/swiftui/performance-analysis), [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/). They support truthful state, discrete animation, respect for Reduce Motion, and clear ownership; they do not prescribe Coco's copy or glyph timing.

## Implemented and why

| Problem | Correction |
|---|---|
| Chat pill's held/truncated text was copied back into the Activity row. A finished operation could linger there, and a different work item could inherit irrelevant language. | `HermesChat.applyLiveLabel` only updates the pill. `ActivityWork.activityProgressLine` derives its own full phrase from the newest active substantive operation or current objective. Stable row/call IDs and existing ledger remain unchanged. |
| The store engine and chat writer both requested titles and retrospective narration. Different requests could race or repeated records with identical intent could share deduplication keys. | Installed store engine owns titles and retrospective enrichment; standalone chat writer retained for headless clients/fixtures. Keys include the record UUID. Concurrency budgets limit title/live-operation requests (2 each), enrichment (3 concurrent, first 6 eligible completed calls per work). Immediate deterministic descriptions stand when enrichment is unavailable. Budgets are engineering choices, not a global scheduler. |
| A delayed live narration could arrive after its call settled, changed identity, or became obsolete. | Verify record, execution, intent, exact call, active phase, unresolved outcome before publication. Exclude planning and internal machinery. |
| Completed successful operations sometimes kept present tense in detail or differed between list and summary. | Use confirmed past-tense descriptions across surfaces. Do not infer completion of a spawned process or failed/unconfirmed operation. Visible list subtitle prioritizes explicit failure/uncertainty; accessibility retains meaningful summary after the qualifier. |
| Custom tolerant call decoding dropped planning and housekeeping flags. Hidden machinery could become user-facing work after a persistence round trip. | Decode both optional flags, preserve legacy compatibility, consistently exclude internal housekeeping/planning from the projected work steps/counts/retrospective. Keep underlying facts for replay. |
| Activity rows had no running glyph; a detail fallback could animate a paused record. | Use existing `WorkingDots` only for active execution; list and detail share the policy. Suspend decorative timeline while scene is inactive or Reduce Motion enabled; settled icons remain as before. This reuses the established Hermes glyph. |
| Redundant equal-value publication and width measurement in every animated pill frame. | Deduplicate `PresenceStore.update` and live-label writes, measure text outside the animatable frame, key the existing glass transition to conversation identity. Preserve current animation timing and streaming cadence. No device performance gain is asserted. |
| Profile label could show operation text during non-streaming background work. | Generic static fallback for background work, exact stationary keyboard and `is responding` predicate retained during response. Add native UI fixture/assertion and source-policy guard against accidental redesign. |

## Test evidence and remaining work

- 23 portable Swift Testing cases passed using extracted exact policy bodies (ActivityWork and tolerant Call decoding, LiveStatus, WorkNarration, ProfileActivity non-UI portions, and profile presentation functions). The harness excluded SwiftUI colors, host/PresenceStore integration and FoundationModels. It ran the seven new/predicate checks plus sixteen existing pure policy cases. It did not build iOS.
- Three deliberately reintroduced production-policy defects were rejected by their corresponding tests: reusing pill-truncated text in Activity, allowing paused motion, and dropping persisted internal-call flags. Mutations were in a disposable package only.
- The cumulative source gate includes profile header, independent Activity projection and shared activity-motion rules, plus existing sidebar/avatar/cache/streaming rules. The full required test inventory is in `scripts/quality-contract.json`. New Xcode tests and actual host/SwiftUI behavior remain unverified.
- The compaction trace is included DEBUG-only, metadata-only. No host event capture is available; desktop compaction is NOT fixed or inferred from synthetic events. Follow the deferred trace instructions in `quality-gate.md`.
- This is a first targeted increment, not a completed end-to-end fidelity claim. The actual live host title/operation behavior, slow and fast narration transitions, step timeline visual comparison, icon choreography, accessibility, and long-chat streaming/scrolling still require the consolidated native/device checks. Do not turn test thresholds into permission to erase the app's identity.
