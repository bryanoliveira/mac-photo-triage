# Photo Triage — TODO

## Phase 1: Foundation
- [x] 1. Set up Swift Package Manager project, targets macOS 14+, add GRDB dependency
- [x] 2. Implement `ImageAsset` model (JPEG+RAW pairing, extension detection)
- [x] 3. Implement `ImageFolder` scanner (enumerate files, pair RAW/JPEG by stem)
- [x] 4. Implement sentinel file read/write (`SentinelState`: .keep, .trash, .favorite, .reviewed)
- [x] 5. Implement `ProgressStore` (SQLite: last position per folder, last view)
- [x] 6. Configurable `KeyBindings` model + UserDefaults persistence
- [x] 7. `build.sh` + `test.sh` scripts; `make-app.sh` for signed `.app` bundle

## Phase 2: Gallery View (Default)
- [x] 8. Resizable thumbnail grid (`GalleryView` with `LazyVGrid`)
- [x] 9. Thumbnail generation via `CGImageSourceCreateThumbnailAtIndex` (async, per-cell)
- [x] 10. Detail panel on selection (file info, EXIF, action buttons, favorite toggle)
- [x] 11. Favorite toggle from gallery (star badge on thumbnails)
- [x] 12. Filter/sort controls (by date, by state: all/kept/trashed/favorites)
- [x] 13. Navigation to Preview and Triage from detail panel
- [x] 14. Gallery scroll preservation: when returning from Preview or Triage, scroll to and highlight the last-viewed image using `ScrollViewReader`
- [x] 15. Detail panel: "Restore Original" button appears when backup exists; immediately refreshes thumbnail via `asset.thumbnailVersion`
- [x] 16. Targeted thumbnail reload: `ImageAsset.thumbnailVersion` incremented on every file edit; `GalleryThumbnail` uses it as `.task(id:)` so only the edited image reloads

## Phase 3: Preview Mode
- [x] 17. `ZoomableImageView` — pan, zoom (scroll/pinch), fit-to-window; `reloadToken` + `ZoomRequest` commands
- [x] 18. Image navigation (← →)
- [x] 19. 90° rotation baked to file immediately (`CropService.applyRotation`); original backed up first; undoable
- [x] 20. Crop overlay: free-form drag handles, aspect ratio presets, inside-crop rule-of-thirds grid
- [x] 21. Horizon adjust strip inside crop mode: ±15° slider, ±0.5° nudge, reset; shown below image area
- [x] 22. Crop safe zone: crop rect constrained to the largest axis-aligned inscribed rectangle in the rotated image (formula: `safeW = (W·c − H·s) / cos(2θ)`) — no black pixels ever included
- [x] 23. Crop dim overlay covers full container (letterbox areas + rotated image content) using Canvas with even-odd fill; `.clipped()` prevents rotation from bleeding into toolbar
- [x] 24. Apply crop: rotation baked first, then crop applied — single CGContext pass; original backed up; bakes to JPEG at 0.9 compression
- [x] 25. Recrop from original: when backup exists, entering crop mode loads the original file and initializes crop rect centered to current image dimensions; `CropService.applyCrop(sourceURL:)` reads from original
- [x] 26. EXIF overlay toggle (I)
- [x] 27. Favorite toggle from preview (F)
- [x] 28. Trash current image from preview (Delete key + toolbar button)
- [x] 29. Clipping warnings overlay (W) — red highlights, blue shadows, flashing at ~1.4 Hz
- [x] 30. Space key resets zoom to fit-to-window (increments `zoomResetToken`)
- [x] 31. Restore Original button in preview toolbar; refreshes `ZoomableImageView` via `cropVersion`

## Phase 4: Similarity Engine
- [x] 32. dHash implementation (17×16 grayscale → 256-bit, Hamming distance)
- [x] 33. SQLite hash cache (`.photo-triage.db`) via GRDB
- [x] 34. Timestamp extraction from EXIF; capture date stored per asset
- [x] 35. Three-component weighted score: 60% content (dHash + histogram), 30% time proximity, 10% aspect ratio
- [x] 36. Background hash computation with progress indicator
- [x] 37. Color histogram: 16-bucket RGB, computed from 64px CGImageSource thumbnail; L1 distance
- [x] 38. Image pixel dimensions stored per asset (from `kCGImagePropertyPixelWidth/Height`); used for aspect ratio scoring
- [x] 39. DB migration: adds `colorHistogram`, `imageWidth`, `imageHeight` columns if absent; backfills old rows

## Phase 5: Triage Mode
- [x] 40. Side-by-side layout with resizable divider (`HSplitView`)
- [x] 41. Independent zoom/pan per pane (`ControlledZoomableImageView` with shared bindings)
- [x] 42. Action buttons + keyboard: Keep L / R / Both / None
- [x] 43. Keep-left/keep-both advance candidate (not anchor); keep-right swaps anchor; keep-none advances anchor
- [x] 44. Auto-keep on forward navigation (anchor gets `.keep` when advancing)
- [x] 45. Candidate navigation (↑ ↓)
- [x] 46. Open Preview from either pane (P / ⇧P)
- [x] 47. Favorite toggle on either image (F)
- [x] 48. Undo/redo stack for triage decisions
- [x] 49. Clipping warnings in both panes simultaneously (W)
- [x] 50. Guiding grid in both panes simultaneously (H)
- [x] 51. Swap anchor ↔ candidate (S key + toolbar button)
- [x] 52. Candidate filter picker in triage toolbar (All / Loose / Moderate / Strict); threshold applied in `updateCandidates()`; persisted in UserDefaults
- [x] 53. Space resets zoom in both panes simultaneously

## Phase 6: Polish & Integration
- [x] 54. Trash execution (⌘⌫ → move `.trash` files to macOS Trash via `NSWorkspace.shared.recycle`)
- [x] 55. Empty Trash button in gallery toolbar with item count and confirmation dialog
- [x] 56. Settings panel (configurable shortcuts, ⌘,); reset-to-defaults button
- [x] 57. Resume from last position on folder reopen (offer resume dialog)
- [x] 58. Progress statistics: reviewed/total, kept/trashed/favorites shown in toolbar
- [x] 59. Unit tests: DHash, ColorHistogram, CropService, SentinelState, ImageFolder, SimilarityEngine, ProgressStore, KeyBindings (84 tests at the time; see Phase 7)
- [x] 60. EXIF/detail panel timestamps include seconds (`.timeStyle = .medium`)
- [x] 61. Undo/redo for file edits (crop, 90° rotation): undo restores from `.photo-triage-originals/` backup; redo reapplies operation
- [x] 62. Edits preserve original EXIF/TIFF/GPS metadata: `CropService.writeJPEG` copies metadata from the pristine backup via `CGImageDestination`, resets orientation, bumps modify time, keeps capture date, restores the original's filesystem creation date (modification date stays "now"), and stamps `Software`/`UserComment` (replaces the old `NSBitmapImageRep` path that dropped all metadata)

## Phase 7: Polish pass
- [x] 63. Gallery toolbar no longer overlaps: adaptive `ViewThatFits` layouts (labels → icons → filter menu), all controls `fixedSize`; statistics moved to a bottom status bar with progress, counts, analysis progress and thumbnail-size slider
- [x] 64. Decision status everywhere: thumbnail badges (one per corner, trashed thumbnails dimmed), status pill + Keep · Undecided · Trash control in Preview, status pill on both Triage panes, decision control in the detail panel
- [x] 65. Preview ←/→ auto-keeps the photo being left if undecided (undoable; undo navigates back); navigation under a filter never skips a photo
- [x] 66. Triage shows reviewed photos: anchor navigation walks every photo (kept and trashed included); entering Triage starts from the current photo; completion screen past the last photo
- [x] 67. New tone engine (`ToneMapper` → 3D LUT): exposure with highlight shoulder, colour-preserving monotonic shadows/highlights, S-curve contrast, midtone brightness, Lightroom-direction whites/blacks, temperature/tint/vibrance; wide-gamut safe; v1 sidecar migration
- [x] 68. Edit sidebar: live histogram with clip indicators, clipping overlay on the adjusted preview, −100…+100 sliders with double-click reset and per-section reset; edit preview renders are cancellable (no stale results) and reuse a shared `CIContext`
- [x] 69. Exact undo: decisions restore previous state (not "unreviewed"); file edits use before/after snapshots (`EditHistory`) so undo returns to the previous version; Restore Original is undoable; undo labels in menu/tooltips
- [x] 70. `ImagePipeline`: off-main decoding, thumbnail/screen/full tiers, caching, neighbour prefetch, cache invalidation on edit (also fixes stale clipping masks after edits)
- [x] 71. Real zoom: double-click / Z toggles true 100%, zoom around the pointer, mouse-wheel zoom, trackpad pan, +/− keys, zoom % indicator, pan clamping; full resolution loaded on demand; synced zoom in Triage (toggle)
- [x] 72. Keyboard: K keep, U clear, ⌫ trash in Gallery too, ↑/↓ by row, Return/Space open Preview, Esc leaves Triage; "+" works with Shift; shortcuts ignore the Settings window and text fields; edit mode blocks navigation keys instead of discarding the edit
- [x] 73. Gallery context menu, Show in Finder, reopen last folder at launch, persisted layout preferences, toasts for actions, auto-dismissing error banner, Empty Trash confirmation from every entry point (toolbar, menu, ⌘⌫), better empty states
- [x] 74. EXIF read during the folder scan so the date sort is correct immediately; date sort tie-broken by filename (descending sort was not a strict ordering)
- [x] 75. Removed unreferenced stubs (`ImageLoader`, `RAWDecoder`, `UndoService`, `RotationControls`, `ImageRenderer`)
- [x] 76. Unit tests: 150 total at the time (200 after Phase 10) (AppState behaviour, ToneMapper, EditHistory, ImagePipeline/Histogram/clipping, KeyEventMatcher, sorting); UI test stubs for the new behaviour

## Phase 8: iPad app
- [x] 77. Shared source tree builds for iPadOS 17+ (`project.yml` + XcodeGen, `make-ipad.sh`); AppKit/UIKit differences isolated in `Platform/`
- [x] 78. Folder selection through the Files picker with security-scoped access and a remembered-folder bookmark
- [x] 79. iCloud Drive: placeholder/dataless files listed at scan and downloaded on demand (`CloudFiles`)
- [x] 80. Per-folder SQLite database kept in Application Support on iPad (sentinels and backups stay in the folder)
- [x] 81. Empty Trash via `FileManager.trashItem`, with a `Photo Triage Trash` folder fallback
- [x] 82. Hardware-keyboard shortcuts through `UIPress` (same bindings, rebindable in a sheet); hold-to-preview-original
- [x] 83. Touch adaptations: swipe to step in Preview, larger crop handles + edit inset, wider triage divider, Share…
- [x] 84. iPad app icon / accent colour; unit tests compile and run against the iPad target

## Phase 9: Editing from RAW
- [x] 85. `RAWDeveloper` (CIRAWFilter) develops a RAW into the paired JPEG; the RAW is never written
- [x] 86. Negative exposure applied at the RAW stage (highlight recovery from sensor data); other adjustments through the existing tone LUT on the developed image
- [x] 87. Live Edit preview from the RAW (`RAWPreviewSession`), sharing one render path with the saved file; RAW badge in the Edit sidebar
- [x] 88. `EditPlan` describes the sources a photo offers and restores the previous edit; sidecar records `source: "raw"`
- [x] 89. Tests on real RAW input via a synthetic linear-DNG writer (macOS + iPad simulator)
- [x] 90. Tools split by source: crop/straighten/rotate stay on the camera JPEG (its rendering is kept); Light & Color get a JPEG/RAW switch, JPEG by default, crop carried across the switch
- [x] 91. RAW-only photos are editable: the first edit develops `<name>.JPG` beside the RAW and the asset becomes a pair (undoable; re-edits start from the RAW again)
- [x] 92. Unit tests: 182 total

## Phase 10: Crop and compare fixes
- [x] 93. Crop always stays on the straightened photo (`CropGeometry`: exact corner test, fitted/moved/resized); fixes black corners with a locked shape and on very wide photos; `applyCrop` enforces it on save
- [x] 94. New edits start on the photo's own shape (`Original` preset); fixed shapes follow the photo's orientation, with a flip button; the shape is no longer carried from the previous photo
- [x] 95. Compare shows the camera's original JPEG (also when editing from the RAW); on touch, tap the photo to toggle it or hold to peek
- [x] 96. Unit tests: 200 total

## Remaining / Not Yet Implemented
- [ ] A JPEG developed from a RAW-only photo cannot be removed after the session that created it (undo only); consider a "Remove developed JPEG" action
- [ ] RAW editing has only been exercised with synthetic DNGs; check real camera files (CR3/NEF/ARW/RAF) for look, speed on 45 MP files, and RAW-vs-JPEG size differences
- [ ] Highlights/Shadows/white balance still act after development; moving them into the RAW stage (highlight reconstruction, Kelvin white balance) would use more of the RAW
- [ ] iPad: test on a physical iPad — real iCloud Drive folders (download-on-demand, sentinels syncing to the Mac), external SD cards, camera RAW formats, Recently Deleted behaviour per provider
- [ ] iPad: on-screen (no keyboard) equivalents for the less common shortcuts are toolbar-only; consider gestures for keep/trash in Preview
- [ ] Window size/position persistence (last-opened folder is now remembered)
- [ ] Performance testing with 1000+ image folders
- [ ] Menu bar polish (app icon done)
- [ ] UI tests — currently stubbed with XCTSkip; need test image fixture set and a UI test target
- [ ] Keyboard handler: verify arrow key focus without requiring a prior click (local event monitor is in place; needs hardware testing)
- [ ] Thumbnail disk cache (in-memory cache via `ImagePipeline` exists)
- [ ] Crop custom ratio input (free-form text entry; presets implemented, custom entry is not)
- [ ] Multi-select in gallery (⌘-click, shift-click)
- [ ] Local (spatially adaptive) shadows/highlights — the current curves are global, which avoids halos but can flatten local contrast at extreme settings
