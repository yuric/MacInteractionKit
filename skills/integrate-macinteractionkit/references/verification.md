# End-to-end verification

Use synthetic content in a safe workspace. Avoid changing the user's projects or interrupting work. Keep a separate timestamped record of the actions taken. Deriving both expected and observed values from the SDK can hide missing events.

## Before the live run

1. Run the app's tests and build the real target. Cover consent persistence and withdrawal, route changes, pause during sensitive transitions, missing configuration, one recorder per window, retry deduplication and a normal close. Test failed requests using a local stub. Keep account credentials and real screenshots out of fixtures.
2. Note the installed build and the dashboard's baseline for the correct app. Record any applicable shared meter baseline before generating traffic. Scope comparisons to fresh recordings, build and time window. Distinguish pre-existing sessions and concurrent activity.
3. Pick two safe tabs with visibly different contents. Use an independent monotonic clock or timestamped UI test. Note the focus, tab and pointer transitions, including activation clicks. Choose a timing tolerance based on the clock and observation precision before comparing results.

## Exercise three distinct recordings

Use actual app interactions for live verification. Confirm distinct recording IDs in the dashboard. Reopening a replay or switching a tab inside one session does not create a recording.

| Run | Actions | Evidence |
| --- | --- | --- |
| Navigation | Bring the app forward, click a safe control, switch A → B → A, spend different measured intervals in each tab and move the pointer. | Each eligible press appears once in order with the expected section, coordinates and any tagged control. Verify movement, route order and build. |
| Timing | Stay focused and idle past 60 seconds, interact again, switch to another app for a measured interval and return. | Focused time continues during eligible idle time. Active time stops after 60 seconds without eligible activity and restarts with activity. Neither grows in the background. |
| Replay and delivery | Revisit an earlier screen, make a visible change, then close normally after a final safe click. Reopen the app if appropriate. | Earlier and later recordings remain distinct even when they share images. Check the last click, timing and screenshot delivery after teardown. |

Allow the first upload to arrive, usually at least ten seconds. End a section or lose focus to close a timing interval. Poll for expected batches and image uploads with a bounded timeout. Avoid duplicate test runs while delivery is pending. Never manufacture hosted sessions or edit counters to force a match.

- Compare per-section focused and active milliseconds. Count each `sectionTime` delta and final `sectionLeft` delta once. Checkpoints add time without adding visits. The connected SDK normally checkpoints every 30 seconds. Active time includes up to 60 seconds after focus, a click, scrolling or an enabled pointer sample. Focus requires a visible key window in the active app without an attached sheet. Distinguish elapsed time, focused time and estimated activity. Mark dashboard rounding or unavailable raw precision.
- Open each replay in the authenticated dashboard. Play, pause and scrub across transitions. Confirm actual loaded images, aligned markers and correct order. An outline alone cannot confirm a JPEG upload. Compare every expected frame reference with a rendered image or a successful project-scoped lookup. Identical consecutive images can be skipped and separate events can reuse the same JPEG.
- Exercise an excluded view with a harmless, unique synthetic marker. Check the surrounding frames, event metadata and transitions for leakage. Test Stop during queued work with a local stub. Confirm no new capture or queued delivery after withdrawal, preserve the choice across relaunch and test Resume with a fresh session. Allow for requests already received. Restore the user's prior preference after testing.
- Investigate gaps and repeat the affected test. Check window focus, recording scope, nested tracking loops, route identity, configuration precedence, event sequence gaps and teardown. For missing images check the separate `PUT /v1/frames/<sha256>` path and status. The v1.6 collector accepts JPEGs up to 1 MiB. An intermediary may cap uploads below that limit. Keep the event batch limit separate. Verify permissions before changing shared infrastructure.

Report the measured timing differences and any missed or duplicate presses. Count a visual replay once per project and recording with at least one matching stored image. Counts of clicks, frames, files and playback views answer different questions. Flag incomplete image coverage even when a session qualifies.
