# Confirmation dialogs and random built-in patterns

Updated 2026-11-24; iOS 1.0.3 build 55, HarmonyOS buildVersion 128.

## Changes

API key removal now requires a native confirmation dialog on both platforms. Cancel leaves the stored key intact. Deletion affects only the selected provider's local credential.

The dice button requests confirmation and then imports a randomly selected bundled pattern using the existing import pipeline. It does not clear the old canvas before loading a valid replacement. The Agent's explicit `randomize` tool retains its original simulation behavior.

Confirmation requests have monotonically increasing revisions. UI callbacks carry their revision and cannot approve a later request. HarmonyOS no longer requires a polling tick with request=0 between consecutive dialogs. iOS also deduplicates captured requests by revision.

On iOS, presentation is deferred until the current render frame has finished submitting. While the alert is pending, both scheduled and direct drawing are suspended before requesting a Metal drawable. The render queue remains available to process the user's response, after which drawing resumes. Requesting a destructive action ends the research preview so the main canvas being modified is visible.

## Evidence and limitations

The user reported a system alert that remained open and did not respond to taps, not merely an unchanged canvas. The exact original iPhone failure has not been reproduced or conclusively attributed to rendering. The render scheduling change removes concurrent drawable acquisition while confirmation is pending; this is a targeted mitigation, not proof of the original root cause.

Both platform builds succeeded and were installed without deleting app data. The final iOS scheduling change was rebuilt and reinstalled on the iPhone 16 Plus. On that build, a live Agent task requested two successive resets. Both native confirmation buttons responded, both tool results returned confirmed=true, and the task completed. Random-pattern Cancel and Load were exercised through Device Hub; cancellation left the canvas unchanged and Load produced a bundled pattern. API-key deletion displayed the native alert; Cancel returned to settings with the key still present. Actual credential removal was not exercised in this pass.

Shared Metal `gol_games_check` and `gol_agent_check` passed, including consecutive request revisions, cancellation, atomic random-pattern import, session restoration, preview isolation and Agent operations. HarmonyOS confirmation UI tests execute the shipped dialog methods and cover consecutive requests without an idle polling tick, duplicate callbacks, cancellation and the random-pattern prompt. The key-dialog checks verify that opening/canceling never calls secure-store removal, accepting removes only the selected provider, a stale provider dialog cannot remove a different key, and storage failure reports an error without publishing success. Agent streaming and native-confirmation regression tests passed.

Mate 70 reconnected and completed the final physical verification on buildVersion 128: a live Agent requested two resets, both confirmation callbacks returned confirmed=true/applied=true and the task completed. The dice dialog was canceled and then accepted; a bundled pattern appeared on the canvas. The local API-key deletion dialog was shown and canceled, returning to settings with the stored-key delete control still available. Evidence includes confirmation-mate-progress.json, random-loaded.jpeg, delete-key-confirm.json and delete-key-cancel.json in the directory below. The app was then relaunched normally, leaving the transient test canvas.

Local evidence: `out/agent-providers/confirmation-iphone-progress.json`, `confirmation-ios-build.log`, `confirmation-ios-install.log`, `confirmation-games.log`, `confirmation-agent-regression.log`, and `confirmation-agent-native.log`. Diagnostic tests use a transient canvas and preserve user saves. No store upload or remote push.

## iPhone keyboard correction (build 55)

The chat panel previously overlaid a canvas that ignored all safe areas and used fixed coordinates. Its geometry therefore extended underneath the software keyboard. The canvas and chat now occupy sibling views: the canvas remains full-screen, while the chat ignores only container safe areas and retains keyboard avoidance. The composer has an explicit dismiss-keyboard button while focused, and the message scroll view enables interactive keyboard dismissal. Leaving the panel clears focus.

Build 55 was compiled and installed on the iPhone 16 Plus. Through Device Hub, tapping the composer opened the actual software keyboard; the composer and dismiss control remained fully above it. Tapping the dismiss control hid the keyboard and restored the full-height chat layout. No message was sent during this check. Build/install logs: keyboard-ios-build.log and keyboard-ios-install.log under out/agent-providers.
