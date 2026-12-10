# Store material

For 1.0.3, `sh store/capture_agent_scene.sh <simulator> <zh-Hans|en> <output.png>`
launches the simulator-only `GOL_STORE_SCENE=ai-glider` state. It loads a fixed
in-progress conversation and isolated native research preview without reading keys
or making model requests. Chinese uses DeepSeek / deepseek-flash and Chinese text;
English uses DeepSeek / deepseek-flash and English text. The elapsed time stays at eight
seconds. The shared fixture is `mobile/store-agent-scene.json`; its five-cell
snapshot matches the verified four-generation glider example. `StoreScene.json`
records fixture identity and native preview success, not a live model test.
The iOS hook is excluded from physical-device builds. HarmonyOS store screenshots
must come from the Mate70; use cloud foldable/tablet sessions for compatibility
verification, not for additional store screenshot sets.

HarmonyOS debug builds use the same fixture with `aa start -a EntryAbility
-b net.lazyjazz.gameoflife --ps storeAgentScene ai-glider --ps captureLanguage
zh-CN` (or `en-US`). The flag is ignored in release builds and the fixture asset
is omitted from release packages. Preview rendering does not edit the user's
canvas or saves. `StoreScene.json` in app files records preview readiness.

- `listing.md`: names, subtitles, descriptions and keywords (Chinese and English)
  for App Store Connect and AppGallery Connect.
- `creative-plan.json` is the shared scene and caption source: the five original
  1.0.2 scenes (discover, canvas, library, control, save), followed by frozen AI and lightning scenes.
- `sh store/capture_screenshots.sh <iphone-udid> <ipad-udid|none> <raw-dir>
  [phone-prefix]` captures both languages, with `iphone-large` as the default prefix.
- For another simulator use `python3 store/capture_fixed_scenes.py <udid>
  <device-prefix> <raw-dir>`. Each capture records its parameters and SHA-256
  in a device manifest; visual QA remains required.
- Compose with `python3 store/compose_screenshots.py <raw-dir> <output-dir>
  --plan store/creative-plan.json`. This preserves the original blue-gray gradient,
  centered captions, rounded capture and shadow, using actual capture dimensions.
- Native capture hooks load the fixed pattern, zoom and panel after the first
  rendered frame, leaving the board paused. Never mix `LONGMARCH_SMOKE_*` timed
  taps or live playback into store captures. Waits only allow UI animations to settle.
- HarmonyOS uses the same plan on the physical Mate70: map `pattern`, `zoom`,
  `panel`, and localized `save_name` to the corresponding `capture*` Want parameters.
  For AI, use the debug fixture described above. Name raw images
  `mate70-<zh-Hans|en>-<scene>.png` and use the same plan compositor.

For AppGallery updates, prefer the Connect API: upload assets, update
`/publish/v3/app-file-info`, and submit via `/publish/v3/app-submit`. Review locks
listing edits; when replacing screenshots during review, withdraw with
`PUT /publish/v3/version/on-shelf/cancel` (`appId` in the request header and
`versionId` in the JSON body), update the screenshots, verify the saved list,
then submit again. Keep API credentials outside version control.

Support URL: https://github.com/LazyJazzDev/Game-of-Life-Mobile/issues
Privacy policy: https://lazyjazzdev.github.io/Game-of-Life-Mobile/privacy/

Screenshot captions describe visible actions in plain language; keep technical
pattern names inside the app rather than using them as marketing headlines.
The seven scenes use the same fixed content across devices and languages; only
localization and responsive layout differ.

Only upload device-appropriate screenshots. Do not repurpose iPad captures as
iPhone Duo screenshots. Leave Duo empty until genuine device or simulator
captures are available. Header and search creatives must be checked in the
actual App Store device preview, including cropping and legibility; matching
the accepted pixel dimensions alone is not sufficient.

`compose_creative_assets.py <raw-dir> <output-dir>` treats the two creative
placements differently. The 3840×1646 product-page header enlarges the actual
gameplay grid, without text, frames or a whole-screen screenshot; this theme
artwork is shared across languages. The 5244×2950 search assets are complete
localized promotional posters with text and a real application screenshot.
Check both the product-page and search-results modes of the device preview.
These creative assets are experiments only: the user chose to remove both
header and search images from the current release on 2026-10-08. Leave both
placements empty unless the user requests new artwork.

For the medium Dynamic Island display, capture on iPhone 18 Pro (1206×2622):
`sh store/capture_screenshots.sh <iphone-18-pro-udid> none <medium-raw-dir> iphone-medium`, then
`python3 store/compose_screenshots.py <medium-raw-dir> <output-dir> iphone-medium --plan store/creative-plan.json`.
Upload to `IPHONE_DYNAMIC_ISLAND_MEDIUM_PROFILE`, not the Duo profile.

All store scenes must be frozen, including scenes presented as running. A future
running simulation scene must have a dedicated capture fixture that fixes the
generation, cell state, camera, running indicator, counters and elapsed time.
Never run the live simulation for a delay and then take a screenshot. The current
five core scenes are paused; the Agent running fixture is frozen at eight seconds.

For iPhone Duo, explicitly select the active simulator display with an optional
fourth argument to `capture_fixed_scenes.py`: `1` for the outer display, `3` for
the inner display. Change the actual fold state in Device Hub before capture;
selecting a display ID alone does not unfold the device. Check for blank frames.

For Mate70, install the current signed debug HAP, unlock the physical device, then
run `python3 store/capture_mate_scenes.py <hdc-device-id> <raw-dir>` using a Python
environment with Pillow. It uses the shared scene plan and preserves original
JPEG captures next to losslessly converted PNGs.

## Repeatable batch capture

Use the release Python environment with Pillow/NumPy:

```sh
out/release-1.0.3/venv/bin/python store/capture_batch.py --output out/release-1.0.3/batch
```

`capture-devices.json` defines iPhone sizes, iPad mini/11-inch/13-inch, Duo outer
and inner displays, and the physical Mate70. The script boots and installs the
simulator app, runs frozen scene launches, checks for blank images, retries failed
captures, composes complete sets, and writes `preview.html` plus `batch-result.json`.
It never uploads or submits anything. Independent simulators run with `--jobs 2`;
Duo profiles run sequentially because they share one device. Mate70 must be unlocked
and have the current debug HAP installed. Logs are kept per device.

```sh
# Re-capture selected scenes; other scenes remain in the same output directory.
out/release-1.0.3/venv/bin/python store/capture_batch.py --devices ipad-mini ipad-11 ipad --scenes discover save --output out/release-1.0.3/batch
```

`--languages zh-Hans en`, `--retries 1`, and `--app <simulator.app>` are supported.
The simulator driver reads each display's actual Dot Pitch from `simctl io enumerate`.
The camera reference is `DPI * (360 * 0.95 / 64) / (460 / 3)` pixels per cell at zoom 1;
scene zoom multiplies it. Thus cell size in physical inches is constant across display
sizes. The simulator-only bridge applies this camera reference without changing
production controls, shaders, or save data. Never use screenshot resizing to emulate
another device. Each capture manifest includes DPI and the camera reference.

Duo fold-state switching cannot be implemented by powering simulator displays off:
that operation crashes SpringBoard on the current runtime. The default batch
therefore captures the five ordinary iOS profiles and Mate70. For Duo, set the
actual fold state once in Device Hub and run `--devices iphone-duo-outer` or
`--devices iphone-duo-inner`; all scenes/languages are still captured automatically.
Blank-screen verification rejects an inactive display.

In simulator capture mode, the native ruler is explicitly hidden and reports zero
layout inset, so neither the captured ruler nor Agent placement depends on a fade
timer. Ordinary launches keep the original ruler behavior.
Simulator capture mode also presents an empty saved-pattern list without deleting
existing files, and hides the system status bar in library/save sheets. This keeps
modal scenes independent of prior simulator tests and consistent on Duo's cover display.

Mate70 uses the same physical-DPI formula, read from DisplayManagerService's
`DPI<X, Y>` (the mean of both axes), not the logical density. The explicit
`captureCellPixels` launch parameter is accepted only by debug applications.
The frozen Agent preview uses zoom 3 and camera center (0, -8) on every device;
it never auto-fits the viewport during capture. Both platforms hide the ruler.

Poster composition caches the source image bytes, layout, captions and compositor
source hash in `composition-cache.json`. Repeating a batch only recomposes changed
posters; removing that cache forces composition without changing raw captures.
The Mate70 raw captures retain 1316 × 2832 pixels. Its `canvas` entry in the creative
plan composes 1080 × 1920 posters required by AppGallery, preserving the capture's
aspect ratio inside the existing gradient and rounded frame.

`7-lightning` loads Gosper glider gun, uses zoom 0.75 and center (20,24),
and executes exactly 30 display batches of 8 generations. The final temporal
counts sample generations 233 through 240 and remain intact after the simulation
freezes. The lightning and playing controls retain their running appearance.
The iOS batch waits for `store-lightning-evidence.json` before capturing; no
wall-clock playback determines the generation. Use `--scenes lightning` for a
selective rerun across the configured devices and both languages.

## Search artwork update — 2026-11-25

`python store/compose_search_otca.py` reproduces the approved search layout from exact OTCA ON/OFF RLE data: 4×4 macro grid, lower-left glider directed upper-right. The main headline emphasizes AI; secondary copy retains the vast canvas and smooth evolution. Dark background structures use seed 20261125; the main grid receives brighter tonal mapping. This is promotional pattern artwork, not a device capture or a claim that the finite macro grid evolves indefinitely. Sources and macro positions are recorded in `search-otca/source.json`. Existing product-page header is preserved. This explicit search-artwork request supersedes the older instruction to leave that placement empty.

## Capture readiness and review gate — 1.0.4

Always reuse `capture_batch.py` and the native launch fixtures. Do not recreate
screens manually or issue live Agent requests for store screenshots.
`capture_fixed_scenes.py` assigns a unique `LONGMARCH_CAPTURE_TOKEN` to every
ordinary scene launch. The simulator writes `store-capture-ready.json` only after
the requested pattern has loaded; library/save scenes additionally wait for the
native presentation completion callback. Lightning waits for its exact-generation
completion callback. A proof from a previous launch cannot satisfy the token check.
Agent scenes retain their separate `StoreScene.json` no-network fixture proof.

After native readiness, the capture script samples the actual display until three
successive samples are stable and rejects bright launch/home-screen frames. This
is a second presentation check, not a substitute for native readiness. On timeout,
the batch retries the scene set and reports failure instead of silently accepting it.
Use the current simulator build containing this readiness protocol. For heavily
loaded machines prefer `--jobs 1`; stop idle simulators before a selective rerun.

Review contact sheets for every device and language, including fully expanded
modal sheets, visible patterns, hidden rulers, consistent physical cell scale and
AI labels. Inspect representative full-resolution AI images. Store upload must
only use the reviewed batch. Preserve readiness/evolution/Agent proofs alongside
raw images. UI screenshot fixtures are simulator-only; review keys never belong
in a screenshot fixture or a distribution bundle.

Search artwork sizing (2026-12-08): the iPhone/iPad storefront displays the full 3:2 image. Enlarge the original composition by 1.5× about its center, retaining the 3840×2560 output. `search-safe.jpg` now previews the full image rather than a tight crop; judge text size against full-width phone/tablet placement.

## Mainland availability review evidence

`python store/capture_region_review.py <simulator-udid> <output-dir>` captures
the Chinese and English restricted OpenAI UI. Install the current simulator app
first. It removes stale readiness evidence and waits for the new proof and stable
frames. The simulator-only `GOL_REGION_REVIEW_SCENE=mainland` input represents a failed connection plus CHN and exercises
the production diagnostic decision and UI without network requests; it is excluded from
physical-device builds. Label these as simulated storefront evidence, never as
a live mainland-network test. These screenshots belong only in App Review
attachments, not public store screenshot sets.
