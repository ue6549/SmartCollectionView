# Boundary Hysteresis Proposal

**Author:** Claude Opus 4.5  
**Date:** December 7, 2025  
**Status:** Proposal (Not Implemented)

---

## Problem Statement

Items at the edge of the overscan range rapidly flip between `active` and `placeholder` states during scrolling. This causes:
1. Visual flickering at item boundaries
2. Unnecessary JS state updates
3. Native view hierarchy churn

### Previous Attempts Failed Because:
1. Hysteresis was applied to BOTH promotion and demotion
2. Items never got promoted (thresholds were too aggressive)
3. Logic was applied in the wrong place (range calculation vs activation decision)

---

## Proposed Solution: Demote-Only Hysteresis

**Key Insight:** Only apply hysteresis on DEMOTION, not promotion.

- **Promotion** (placeholder → active): Immediate, at overscan boundary
- **Demotion** (active → placeholder): Delayed, at overscan boundary + margin

This ensures:
- Items always appear when they should (no blank spaces)
- Items stay active slightly longer than strictly necessary (prevents flicker)

---

## Design

### Constants

```objc
// Hysteresis margin in items (not pixels)
// Item must be this many items OUTSIDE overscan to demote
static const NSInteger kDemoteHysteresisItems = 1;
```

### Implementation Location

**In `SmartCollectionViewScheduler.m` → `requestItemsIfNeededInternal`**

Currently:
```objc
// Items exiting overscan get demoted to placeholder
if (i < overscanStart || i > overscanEnd) {
    if (![_previousActivationMap[indexKey] isEqualToString:@"placeholder"]) {
        activationMapDelta[indexKey] = @"placeholder";
    }
}
```

Proposed:
```objc
// Items exiting overscan: apply hysteresis before demoting
NSInteger demoteStart = overscanStart - kDemoteHysteresisItems;
NSInteger demoteEnd = overscanEnd + kDemoteHysteresisItems;

// Clamp to valid range
demoteStart = MAX(0, demoteStart);
demoteEnd = MIN(self.owner.totalItemCount - 1, demoteEnd);

// Only demote if item is OUTSIDE the hysteresis zone
if (i < demoteStart || i > demoteEnd) {
    if (![_previousActivationMap[indexKey] isEqualToString:@"placeholder"]) {
        activationMapDelta[indexKey] = @"placeholder";
        SCVMemoryLog(@"📉 Demoting index %ld (outside hysteresis zone [%ld, %ld])", 
                     (long)i, (long)demoteStart, (long)demoteEnd);
    }
} else if (i < overscanStart || i > overscanEnd) {
    // Item is outside overscan but inside hysteresis zone - keep current state
    SCVMemoryLog(@"⏸️ Index %ld in hysteresis zone - keeping state", (long)i);
}
```

### Diagram

```
                    OVERSCAN RANGE
                ┌──────────────────┐
                │                  │
     ◀──────────┼──────────────────┼──────────▶  scroll direction
                │                  │
                └──────────────────┘
        ◀─────▶                      ◀─────▶
        demote                        demote
        margin                        margin
        
     [════════════════════════════════════════]
            KEEP ACTIVE ZONE (overscan + margin)
            
Items inside overscan: ACTIVE (immediate)
Items in margin zone: KEEP CURRENT STATE (no change)
Items outside margin: DEMOTE TO PLACEHOLDER
```

---

## Safety Checks

### 1. Never Demote Visible Items

```objc
NSRange visibleRange = [self visibleRange];
NSInteger visibleStart = visibleRange.location;
NSInteger visibleEnd = NSMaxRange(visibleRange) - 1;

// NEVER demote items in visible range
if (i >= visibleStart && i <= visibleEnd) {
    // Force active, regardless of other logic
    if (![_previousActivationMap[indexKey] isEqualToString:@"active"]) {
        activationMapDelta[indexKey] = @"active";
    }
    continue; // Skip demotion logic
}
```

### 2. Logging for Debugging

```objc
#define HYSTERESIS_DEBUG 1

#if HYSTERESIS_DEBUG
    SCVMemoryLog(@"🔄 Hysteresis check: index=%ld, overscan=[%ld,%ld], demoteZone=[%ld,%ld], visible=[%ld,%ld]",
                 (long)i,
                 (long)overscanStart, (long)overscanEnd,
                 (long)demoteStart, (long)demoteEnd,
                 (long)visibleStart, (long)visibleEnd);
#endif
```

### 3. Fallback

If items still don't render, add emergency promotion:

```objc
// Emergency: if item is in buffer range but has no activation state, promote it
if (!activationMap[indexKey] && i >= bufferStart && i <= bufferEnd) {
    activationMapDelta[indexKey] = (i >= overscanStart && i <= overscanEnd) ? @"active" : @"placeholder";
    SCVMemoryLog(@"🚨 Emergency activation for index %ld", (long)i);
}
```

---

## What's Different This Time

| Previous Attempt | This Proposal |
|------------------|---------------|
| Hysteresis on BOTH promote and demote | Hysteresis on DEMOTE only |
| Complex range calculation changes | Simple post-calculation adjustment |
| No logging | Detailed logging for debugging |
| No safety checks | Never demote visible items |
| No fallback | Emergency promotion fallback |

---

## Implementation Steps

1. **Add constant** `kDemoteHysteresisItems = 1`
2. **Modify demotion logic** in `requestItemsIfNeededInternal`
3. **Add safety check** for visible items
4. **Enable logging** for debugging
5. **Test with small margin** (1 item)
6. **If working**, consider increasing to 2 items

---

## Expected Outcome

- Items at overscan edge stay `active` slightly longer
- Reduces activation flip rate at boundaries
- No blank spaces (promotion is still immediate)
- Easy to debug with logging
- Easy to disable if it causes issues (set margin to 0)

---

## Rollback Plan

If this causes blank items or other issues:

```objc
static const NSInteger kDemoteHysteresisItems = 0; // Disable hysteresis
```

This reverts to current behavior without code changes.

---

## Testing Checklist

- [ ] Items render on launch (no blank spaces)
- [ ] Scrolling right: new items appear correctly
- [ ] Scrolling left: new items appear correctly
- [ ] Edge items don't flicker during slow scroll
- [ ] Fast scroll still works (items appear, maybe with placeholder first)
- [ ] Stopping mid-scroll: all visible items are active
- [ ] Log output shows hysteresis zone working

