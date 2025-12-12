# Safe Range Calculation Proposal

**Author:** Gemini 3.0  
**Date:** December 11, 2025  
**Status:** Proposal

---

## 1. The Problem: "Catastrophic Dropout"

**Symptom:**
Items in the visible range momentarily disappear and reappear at the exact same position without shifting. This indicates an unmount/remount cycle triggered by a transient state where the system believes the items are no longer visible.

**Root Cause Analysis:**
The current `visibleRange` calculation has a "fallback" mode for when layout data is missing or incomplete (e.g., initial load). If this fallback logic triggers *after* the initial load—while scrolled deep into the list—it returns a default range (e.g., `[0, 10]`).

This happens if:
1. `cumulativeOffsets` are temporarily cleared or mismatched during a batch update.
2. `layoutCache` is being rebuilt.
3. `viewportSize` momentarily reports as zero (unlikely during scroll, but possible).
4. `itemCount` check passes, but the binary search fails to find an intersection due to data synchronization issues.

**The Failure Chain:**
1. Scrolled to index 50.
2. Transient data glitch -> `visibleRange` returns `[0, 10]`.
3. Scheduler calculates `bufferRange` -> `[0, 15]`.
4. Scheduler emits update to JS.
5. JS receives update, sees index 50 is NOT in `bufferRange`.
6. JS **unmounts** index 50 (Disappear).
7. Next frame: Data restored -> `visibleRange` returns `[45, 55]`.
8. JS **remounts** index 50 (Appear).

## 2. The Solution: "Stale-While-Recompute" Safety Guard

We must prevent the Scheduler from emitting a "default" range if we know we are scrolled significantly. If the calculation fails to find the current position, it is safer to return the **last valid cached range** than to reset to the start of the list.

### 2.1 Logic Changes in `visibleRange`

Current Logic:
```objc
if (no_layout_data) {
    return [0, initialNumToRender]; // Fallback
}
```

Proposed Logic:
```objc
// 1. Detect if we are effectively "lost"
BOOL calculationFailed = (startIndex == 0 && endIndex <= initialNumToRender && self.scrollOffset.x > someThreshold);

// 2. If lost, prefer the cache
if (calculationFailed && self.cachedVisibleRange.length > 0) {
    SCVLog(@"⚠️ visibleRange calculation returned default start range while scrolled (offset=%.1f). Preserving stale cache: %@", self.scrollOffset.x, NSStringFromRange(self.cachedVisibleRange));
    return self.cachedVisibleRange;
}
```

### 2.2 Invariants
1. **Never Reset on Non-Zero Scroll:** If `contentOffset.x > itemSize.width * 2` (roughly), a calculated range of `[0, N]` is almost certainly wrong.
2. **Preserve Cache:** It is better to show "stale" correct items (which might be slightly off-screen) than to show "fresh" wrong items (which unmount the visible ones).

## 3. Implementation Plan

1.  **Modify `SmartCollectionViewScheduler.m`**:
    *   In `visibleRange` method:
    *   After the calculation (binary search or layout scan), add a sanity check.
    *   If `scrollOffset` indicates we are deep in the list, but the result is at the start (index 0), AND the `scrollOffset` doesn't match index 0's position, discard the result and return `cachedVisibleRange`.

2.  **Thresholds**:
    *   Use `defaultItemSize.width` or a fixed constant (e.g., 50pt) to determine "significant scroll".

3.  **Logging**:
    *   Add a specific log when this safety guard triggers to confirm the theory.

## 4. Why this fixes the flicker
By preventing the transient `[0, 10]` emission, JS never receives the instruction to prune index 50. The view remains mounted during the split-second data glitch. When the correct data returns next frame, the range updates naturally.

---
**Related Documents:**
- `docs/design/gpt5_1_boundary_hysteresis_final.md` (Addresses edge flickering)
- `docs/implementation/smartcollectionview-poc-implementation.plan.md` (Original Plan)

