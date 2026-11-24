# Agent capsule motion and model selection

Updated 2026-11-24. Installed iOS 1.0.3 build 53 and HarmonyOS 1.0.3 buildVersion 127, preserving app data.

## Motion defects and fixes

The previous SwiftUI DragGesture measured translation in the moving capsule's local coordinate system. Moving that view changed the coordinate system used by subsequent events. GestureState also reset the drag offset separately from the docking transition. The entire position subtree had a ruler animation modifier, so unrelated position changes could enter another animation transaction.

The collapsed iOS capsule now has a UIKit hosting container. UIPanGestureRecognizer measures translation in its stationary full-screen parent. During touch, position follows the gesture directly. On release, velocity projects the selected edge and UISpringTimingParameters/UIViewPropertyAnimator settle the capsule. New touches sample the presentation layer, so an in-flight spring can be interrupted without jumping to its final model position. Hit testing uses presentation bounds while animating and passes all other touches through to the canvas. Rotation cancels the old coordinate-space gesture and re-centers on the chosen edge. There is no PencilKit dependency.

HarmonyOS previously sampled layout every 250 ms and animated each sample for 120 ms. This left roughly 130 ms stationary intervals between samples. A separate 16 ms UI timer now reads five cached layout scalars from native.canvasLayout; the 250 ms business-status JSON polling stays unchanged. The render thread publishes canvas bounds and its already-animated ruler inset under the existing status mutex. ArkUI applies these samples directly, without restarting an extra animation. The timer skips background updates and is cleared on teardown/privacy exit.

## HarmonyOS visual changes

Settings uses the system gearshape SymbolGlyph, rather than an emoji character. Provider/model selectors have transparent backgrounds, with a compact monochrome chevron close control. The collapsed entry uses the system message_on_message symbol. Key-sheet actions use plain tinted labels instead of three adjacent filled capsules. Provider/model fonts and widths were reduced to accommodate the model identifier.

## Model selection policy

/models is an account-visible catalog, not proof of fitness for this Agent. OpenAI options are the intersection of that response with a reviewed ordered list:

- gpt-6.2-astra: complex reasoning.
- gpt-6.2-sol: general agent work.
- gpt-5.4-mini: lower-cost option.

Only canonical aliases are shown; duplicate dated snapshots, legacy generations and specialized audio/image/realtime models are excluded. An account with no eligible model sees an empty-list error, not an implicit fallback to an unsupported option. Existing selections absent from the filtered list are replaced using the established preference order. DeepSeek remains separately configured, defaulting to Flash.

This does not claim GPT-4.1 is shut down: its removal is an application selection decision. Catalog presence alone also cannot guarantee sufficient account credit or that every future request succeeds.

References reviewed:

- https://developers.openai.com/api/docs/models
- https://developers.openai.com/api/docs/models/gpt-6.2-astra
- https://developers.openai.com/api/docs/models/gpt-6.2-sol
- https://developers.openai.com/api/docs/models/gpt-5.4-mini
- https://developer.apple.com/documentation/uikit/uipangesturerecognizer
- https://developer.apple.com/documentation/uikit/uispringtimingparameters
- https://developer.apple.com/documentation/uikit/uiviewpropertyanimator

## Validation

Both builds succeeded and were replacement-installed on the connected physical devices. iPhone top/bottom drags and opening chat were verified through Device Hub, and the model dropdown visibly contained the three curated choices. The user tested slow dragging, flicking and re-grabbing and confirmed: “已明显顺滑，手感合适”.

Mate 70 rendered the system gear and transparent selector row correctly. After the final build 127 install the user tested ruler appearance/return and confirmed: “已连续顺滑”.

The account's live /models response contained all three selected OpenAI aliases. Swift and ArkTS model-filter tests pass account intersection, ordering, duplicate removal and no legacy fallback. Existing Agent streaming/tool/cancellation regression tests also pass.

Reproduce filtering tests from the repository root:

```sh
swiftc ios/agent/AgentProvider.swift ios/tests/agent_models.swift -o /tmp/gol-agent-models
/tmp/gol-agent-models
node harmonyos/tests/agent_models.cjs
node harmonyos/tests/agent.cjs
```

Local build/test logs and screenshots: out/agent-providers/ios-motion-build.log, harmony-build.log, motion-agent-regression.log, mate-motion-ui.jpeg. The screenshot precedes the final smaller selector-font adjustment. No release upload or remote push was performed.
