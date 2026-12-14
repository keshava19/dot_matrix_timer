# Play Store listing — Dot Matrix

Last updated for **v1.3.10+17** (2026-12-14).

## Listing text (files in this folder)

| File | Play field | Play limit | Notes |
|---|---|---|---|
| `short_description.txt` | Short description | 80 characters | One line, no trailing newline needed |
| `full_description.txt` | Full description | 4000 characters | Plain text; Play renders `•` bullets |
| `release_notes.txt` | "What's new" for the current version | 500 characters | Rewritten every release |

The app name is entered in the Play Console, not stored here: **Dot Matrix**
(30-character limit).

## Graphics

- [x] App icon — `icon_512x512.png`, 512 × 512, RGB.
- [x] Feature graphic — `feature_graphic_1024x500.png`, 1024 × 500, RGB.
- [x] Phone screenshots — `screenshot_phone_01.png` … `screenshot_phone_07.png`,
      7 files, 1080 × 2400 portrait. Play requires at least 2 and allows up to 8.
  - [x] Idle grid
  - [x] Running timer with header
  - [x] Scrub preview
  - [x] Completion flash
  - [x] Done state
  - [x] Background notification in shade
  - [x] (Optional) dimmed/burn-in state
- [ ] 7-inch tablet screenshots — optional; not supplied (no tablet layout).
- [ ] 10-inch tablet screenshots — optional; not supplied.
- [ ] Promo video — optional; not supplied.

### Graphics are unchanged for 1.3.10

1.3.10 is a runtime optimisation with **pixel-identical visuals**: the dot grid,
readout, hint line and burn-in fade cadence are unchanged. The existing
screenshots, icon and feature graphic therefore still represent the app and do
**not** need re-capturing.

## Brand references

- Background: pure black `#000000`
- On / neon (dots, readout): `#39FF14`
- Notification accent (Android notification colour): `#1B7F0E`
- Wordmark: monospace, title case "Dot Matrix"
- Launcher assets: `android/app/src/main/res/mipmap-*`
- Sound assets: `assets/sounds/start.ogg`, `assets/sounds/end.ogg`

## File naming convention

- `icon_512x512.png`
- `feature_graphic_1024x500.png`
- `screenshot_phone_01.png` … `screenshot_phone_08.png`

## Validation

Run the committed checker after changing any asset or listing text:

```bash
python3 store/play-listing/validate_assets.py
```

It verifies the required files exist, enforces the exact icon and feature-graphic
dimensions, checks the screenshot count/orientation/size, and reports character
counts against the Play limits.

## Per-release checklist

1. Bump `version:` in `pubspec.yaml` and add a `CHANGELOG.md` entry.
2. Rewrite `release_notes.txt` for the new version (≤ 500 characters, user-facing).
3. Update `short_description.txt` / `full_description.txt` only if user-visible
   behaviour changed; re-capture screenshots only if the UI changed.
4. `python3 store/play-listing/validate_assets.py` — must pass.
5. `flutter build appbundle --release --obfuscate --split-debug-info=build/debug-info`
   and keep `build/debug-info` with the release (needed to symbolicate obfuscated
   crash reports).
6. Tag `v<version>`; the Release APK workflow builds the signed AAB/APKs, uploads
   debug symbols and the R8 mapping, and creates a **draft** GitHub release.
7. Play Console: upload the AAB, attach the mapping file (`build/app/outputs/mapping/release/mapping.txt`),
   copy the release notes, then roll out.
8. Publish the draft GitHub release so the per-ABI APK downloads stay available.
