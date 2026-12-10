# Store screenshots

Read `README.md` before changing or running the screenshot workflow.

- Reuse `capture_batch.py`, `capture_fixed_scenes.py`, and `creative-plan.json`.
  Extend the existing launch fixtures for new scenes; do not manually reconstruct
  screens or run real Agent requests to obtain promotional captures.
- Keep scenes deterministic across languages/devices: fixed simulation generation,
  fixed Agent transcript and progress, DPI-based cell scale, hidden rulers, and
  stable icon orientation. Preserve the approved poster style.
- Wait for this launch's native readiness proof and stable rendered frames. A
  fixed sleep, process launch success, or an old proof file is not sufficient.
- Review every device/language contact sheet and representative full-size images
  before uploading. Reject launch screens, partial sheets, missing patterns, and
  inactive foldable displays. Use selective script reruns to repair failures.
- Keep keys out of fixtures, screenshots, logs, and packaged apps. Uploading draft
  assets does not authorize submitting a version for review.
