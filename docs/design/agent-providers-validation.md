# Personal API providers and canvas capsule validation

Validated on 2026-11-24. Implementation: `692a3c9`; diagnostic readiness fix: `cee9beb`.

The user narrowed provider scope to **DeepSeek and OpenAI**. Other providers are intentionally deferred.

## Implementation and evidence

| Requirement | Evidence |
| --- | --- |
| Collapsed capsule draggable, top/bottom center docking | Both physical clients dragged successfully; Mate layout dumps record top and bottom bounds. Position derives from native normalized canvas bounds, not full-screen center. |
| Retain selected edge and re-center after actual layout rotation | iPad mini simulator rotated portrait → landscape with top docking, then landscape → portrait with bottom docking. Both remained centered in the resized canvas. Ordinary phones retain their existing orientation policy. |
| Reveal ruler by moving capsule inward | iPad landscape pan visibly revealed top ruler and displaced capsule inward. Mate bottom text moved from y=2345 to y=2289 during ruler visibility. Both use the native ruler inset/opacity. |
| Provider/model dropdowns, gear, official key links | Real iPhone menu contains exactly DeepSeek/OpenAI; both clients populate models from authenticated `/models`. Settings precede dropdowns; official URLs are defined in each AgentProvider source. |
| User-owned credentials, no bundled key | Keychain on iOS and Asset Store on HarmonyOS. Package audit found no AgentCredential.key. Real-device imports exercised secure add/read/overwrite; each one-shot diagnostic file is removed. |
| Missing-key prompt and locked chat | Simulator verified automatic sheet on selecting unconfigured provider. Physical iPhone and Mate settings removed their local DeepSeek key copy; chat showed missing-key notice and disabled input/send. Keys were restored afterward and live calls passed again. |
| User messages right-aligned in bubbles | Physical iPhone screenshot/Device Hub observation; Harmony layout implementation aligns user rows to End and applies bubble padding/background. |
| Live DeepSeek and OpenAI on both physical devices | All four completed `canvas_state` → `task_complete` without canvas mutation. OpenAI uses Responses; DeepSeek uses Chat Completions. |

## Builds and regression

- iPhone 16 Plus: iOS 1.0.3 build 52, Xcode-signed physical build.
- Mate 70: HarmonyOS 1.0.3 buildVersion 126, replacement install preserving app data; rebuilt after diagnostic readiness fix.
- Agent protocol regression passes OpenAI tool continuation/request fields and DeepSeek SSE UTF-8 fragments, reasoning, cancellation, consent and HTTP errors.
- Commit hooks passed. LongMarch unchanged; macOS Vulkan was not exercised.

Local evidence is under `out/agent-providers/` (not committed because device logs may contain unrelated private data):

- `iphone-deepseek/progress.json`, `iphone-openai/progress.json`
- `mate-deepseek/progress.json`, `mate-openai/progress-final.json`
- `iphone-key-deleted.png`, `mate-key-deleted.json`
- `iphone-deepseek/restored.json`, `mate-deepseek/restored.json`
- `mate-openai/docked.json`, `mate-ruler.json`, `ipad-rotated-bottom.png`
- `agent-regression.log`, `harmony-build.log`

## Test limitations and corrections

Live validation used a read-only canvas query, not an exhaustive evaluation of every model or complex construction task. API keys were safely staged through development-only import rather than exposed in shell arguments or screen recordings; secure-field keyboard entry was not separately exercised. iPad rotation is simulator coverage, not a physical foldable-device test.

The unsigned Ninja simulator app cannot exercise Keychain reliably; real signed iPhone results are authoritative for key storage/API calls. Initial Mate staging incorrectly used an inaccessible path; hdc returned exit zero with `[Fail]`. The probe now checks that output and uses the debug application's sandbox path. This was not an Asset Store defect.

The Harmony diagnostic initially marked a smoke request started before `/models` completed. It now waits for a nonempty selected model, and the rebuilt package passed automatic OpenAI execution. Both devices were restored to DeepSeek and normal launch after testing. Only the iPad simulator newly started for this test was shut down; the user's existing iPhone simulator remains running.
