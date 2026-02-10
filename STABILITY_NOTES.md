# Stability Notes

This document tracks critical stability-sensitive changes and their intent. Do not change these without review.

## Revert Points

1. Global mouse monitor dispatch
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Marker: `IMPORTANT (stability): Global NSEvent monitors deliver on a background thread.`
   - Description: Global `NSEvent` monitors run on a background thread. All state/UI changes must be marshaled to main to avoid SwiftUI crashes/freezes.

2. AppleScript execution queue
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Marker: `IMPORTANT (stability): Do NOT hop to main synchronously here.`
   - Description: `runAppleScript` must not use `DispatchQueue.main.sync`; that can deadlock with background tab refreshes and freeze the app after permissions/minimize cycles.

3. Keep overlays visible when app is active
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Marker: `REVERT POINT: Keep overlays visible even when ScreenRedactorPro is active.`
   - Description: Hiding overlays while the app is active breaks the core use-case (redactions not visible behind the app).

4. Peekhole label visibility
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Description: The “REDACTED” label is hidden when peekhole is active to avoid text showing inside the hole.

5. Overlay z-order must stick to its window
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Marker: `orderOverlay` / `orderOverlayInitial` / `updateOverlayPositions`
   - Description: Redaction overlays must never float above unrelated apps. They should stay attached to their own window’s z-order (order above their window only), even when ScreenRedactorPro is frontmost.

6. Chrome tab isolation via active-tab-only matching
   - Location: `Sources/ScreenRedactorPro/Managers/WindowManager.swift`
   - Marker: `CRITICAL (Chrome tab isolation): Only use active-tab matches to derive window IDs.`
   - Description: For Chrome, tab-level redaction must be derived from the active tab only. Falling back to “any matching tab” causes a single tab toggle to redact the entire window. Ask before changing this.
