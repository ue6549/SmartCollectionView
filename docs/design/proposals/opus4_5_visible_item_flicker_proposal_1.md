# Visible Item Flicker Fix Proposal

**Author:** Opus 4.5  
**Date:** December 11, 2025  
**Status:** Proposal (Updated with clarification)

---

## 1. Problem Statement

**Observed Behavior:**
- Items flicker/blink **during scrolling** (not when idle)
- After the blink, items appear at the **expected position** (no shift left/right)
- Flicker is intermittent, not on every scroll event
- No placeholders are visible during the flicker
- Increasing hysteresis margin (to 5) reduced but did not eliminate flickers

**Clarification:**
This is NOT about items being unmounted while idle. The flicker occurs mid-scroll as a momentary visual "blink" where the item briefly becomes invisible or redraws.

**What This Rules Out:**
- Full unmount/remount cycle (too slow, would show blank/placeholder)
- Layout shift (items would end up at different positions)
- Range calculation returning wrong indices (items would shift)

**What This Suggests:**
The flicker is a **rendering artifact during scroll**. Something is triggering a visual redraw or brief invisibility of items that are continuously mounted and in the correct position.

---

## 2. Hypothesis: "Scroll-Time Render Storm"

### 2.1 Primary Hypothesis: Redundant Updates During Scroll

During active scrolling, the following chain fires repeatedly:

1. `scrollViewDidScroll` fires (60+ times/second)
2. Scheduler recalculates `visibleRange`, `overscanRange`, `bufferRange`
3. Even if ranges are **unchanged or minimally changed**, an `onUpdateIndices` event is emitted
4. JS receives the event and calls `setActivationStates` / `setRenderedIndices`
5. React triggers a re-render cycle for `itemsToRender`
6. Even though content is identical, the **render cycle itself** causes a brief visual artifact
7. Native views may receive redundant `setFrame:` or layout calls that trigger a redraw

**Why hysteresis helped:** With margin=5, items near the edge don't flip activation states as often, reducing the frequency of updates and thus the flicker rate.

### 2.2 Secondary Hypothesis: Frame/Layout Churn During Scroll

Even if JS doesn't re-render, the native side might be:

1. Recalculating item frames on every scroll event
2. Calling `setFrame:` with the same values (still triggers layer update)
3. Updating `contentSize` frequently (causes scroll view internal relayout)
4. Calling `setNeedsLayout` / `layoutIfNeeded` unnecessarily

Each of these can cause a momentary visual glitch as Core Animation processes the update.

### 2.3 Tertiary Hypothesis: Compositor Layer Thrashing

During scroll, if views are being:
- Added/removed from render layers
- Having their `shouldRasterize` or compositing properties changed
- Clipped in/out of the scroll view's visible bounds

...the GPU compositor may briefly show a blank frame for that view.

### 2.4 Key Insight

The flicker correlates with **update frequency**, not **update correctness**. The items are at the right place, the state is correct, but the **act of updating** (even to the same value) causes visual noise.

---

## 3. Investigation Plan

Before implementing a fix, we can confirm which path is causing the flicker:

### 3.1 Add Diagnostic Logs

| Location | What to Log |
|----------|-------------|
| `scrollViewDidScroll` | Count how many times `requestItemsIfNeeded` is called per second |
| `requestItemsIfNeededInternal` | Log when emission is skipped vs when it fires |
| `SmartCollectionView.tsx` | Log render count and reason during scroll |
| Native `setFrame:` calls | Log when frame is set to same value (redundant update) |

### 3.2 Profiling

1. Use Instruments → Core Animation to check for layer redraws during scroll
2. Use Instruments → Time Profiler to see if JS bridge is saturated during scroll
3. Check if `CATransaction` implicit animations are firing

### 3.3 Hypothesis Verification

| Test | Expected Result if Hypothesis Correct |
|------|--------------------------------------|
| Disable all emissions during scroll | Flicker stops (confirms update frequency is the cause) |
| Disable `setActivationStates` in JS | Flicker reduces (confirms JS re-render churn) |
| Wrap all native layout in CATransaction | Flicker reduces (confirms implicit animation issue) |

---

## 4. Proposed Fixes (Prioritized)

### Fix 1: Skip Emission When Nothing Changed (High Impact)

**Rationale:** If `overscanRange` and `activationMapDelta` are both unchanged, don't emit at all.

**Current State:** We gate on `overscanRangeChanged || needed.count > 0`. But we still emit if `overscanRange` changed even by 1 index.

**Proposed Enhancement:**
Add a stricter gate: only emit if the delta contains **visible items** changing state.

```objc
// In requestItemsIfNeededInternal:
BOOL visibleItemsChanging = NO;
for (NSNumber *idx in activationMapDelta.allKeys) {
    if (NSLocationInRange([idx integerValue], visibleRange)) {
        visibleItemsChanging = YES;
        break;
    }
}

// Only emit if visible items are affected or new items needed
BOOL shouldEmit = visibleItemsChanging || needed.count > 0;
```

**Why this helps:** If only edge items (outside visible) are changing state, there's no visual reason to emit. The current implementation emits on any overscan change, which triggers JS re-renders.

### Fix 2: Avoid Frame Updates for Unchanged Values (High Impact)

**Rationale:** Calling `setFrame:` with the same value still triggers a CALayer transaction.

**Implementation:**
In any place where `setFrame:` is called on item views:

```objc
CGRect newFrame = /* calculated frame */;
if (!CGRectEqualToRect(view.frame, newFrame)) {
    view.frame = newFrame;
}
```

This prevents redundant layer updates during scroll.

### Fix 3: Coalesce JS State Updates More Aggressively

**Rationale:** Even with `startTransition`, multiple state updates cause render churn.

**Implementation:**
In `handleUpdateIndices`, combine both state updates into a single batch:

```typescript
// Instead of two separate setState calls:
React.startTransition(() => {
    // Merge both updates into renderedIndices only
    // activationStates could be derived from renderedIndices + overscanRange
    setRenderedIndices(prev => /* merge logic */);
});
```

Or consider: **Remove `activationStates` from React state entirely**. Use a ref instead, since activation doesn't affect what renders—only how it renders (opacity/placeholder). This eliminates half the state updates.

### Fix 4: Throttle Native Emissions During Active Scroll

**Rationale:** During fast scroll, emitting 60x/second is excessive. Items can't render that fast anyway.

**Implementation:**
Already have CADisplayLink throttling. But consider:
- Emit at most once per 2-3 frames during active scroll
- Or only emit when scroll velocity drops below threshold

```objc
// In requestItemsIfNeeded:
CGFloat velocity = /* from scroll view */;
if (velocity > kHighVelocityThreshold) {
    // Skip emission during fast scroll, rely on cached state
    return;
}
```

### Fix 5: Ensure No Implicit Animations on Scroll

**Rationale:** Any property change during scroll can trigger implicit CAAnimation.

**Implementation:**
Wrap the entire `scrollViewDidScroll` handler:

```objc
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    
    // All scroll handling code...
    
    [CATransaction commit];
}
```

### Fix 6: Remove `activationStates` from React State (Experimental)

**Rationale:** `activationStates` is the primary source of render churn. If we can derive it instead of storing it, we eliminate half the state updates.

**Implementation:**
```typescript
// Instead of state:
// const [activationStates, setActivationStates] = useState({});

// Use a derived value:
const activationStates = useMemo(() => {
    const states: Record<number, 'active' | 'placeholder'> = {};
    for (const idx of renderedIndices) {
        // Derive from overscanRange (received in last event, stored in ref)
        states[idx] = overscanRangeRef.current.includes(idx) ? 'active' : 'placeholder';
    }
    return states;
}, [renderedIndices]);
```

**Trade-off:** Requires keeping `overscanRange` in a ref. But eliminates `setActivationStates` calls entirely.

---

## 5. Recommended Approach

**Phase A: Reduce Update Frequency (Quick Wins)**
1. **Apply Fix 1** - Skip emission when only non-visible items change (native, low risk)
2. **Apply Fix 2** - Guard `setFrame:` calls with equality check (native, low risk)
3. **Apply Fix 5** - Wrap `scrollViewDidScroll` in CATransaction (native, low risk)

**Phase B: Reduce JS Render Churn**
4. **Apply Fix 3** - Coalesce JS state updates or derive `activationStates`
5. **Consider Fix 6** - Remove `activationStates` from state entirely

**Phase C: Aggressive Throttling (if still needed)**
6. **Apply Fix 4** - Throttle emissions during high-velocity scroll

**Investigation (if above doesn't work):**
Use the diagnostic logs from section 3.1 to identify exactly when flickers occur relative to emissions and state updates.

---

## 6. Success Criteria

- No visible flicker when scrolling at any speed
- Items in visible range never momentarily disappear
- Memory usage does not significantly increase
- Render count remains stable (no toggle storms in logs)

---

## 7. Related Documents

- [Safe Range Calculation (Gemini 3)](gemini3_safe_range_calculation_proposal_1.md) - Addresses range calculation fallback
- [Boundary Hysteresis (Final)](gpt5_1_boundary_hysteresis_final.md) - Edge item protection
- [JS Render Stabilization](../../../gpt5_1-final%20plan%20for%20js%20render%20stabilisation.md) - React reconciliation optimization

