# Boundary Hysteresis – Comparative Analysis and Final Proposal

**Author:** Gemini 3  
**Date:** December 10, 2025  
**Status:** Final Proposal

---

## 1. Critique of Existing Proposals

### 1.1 Opus 4.5 Proposal (`opus4_5_boundary_hysteresis_proposal.md`)
**Assessment:** Strong conceptual foundation.
- **Pros:** Correctly identifies that hysteresis should only apply to **demotion** (leaving `active` state). Introduces the "Keep State" zone.
- **Cons:** 
    - Logic flow via nested `if/else` is slightly brittle and harder to verify against all permutations.
    - Does not explicitly address the dependency on `bufferRange`. If `bufferRange` is identical to `overscanRange`, the hysteresis zone lies *outside* the buffer, meaning items are unmounted immediately, rendering the hysteresis logic useless.

### 1.2 GPT-5.1 Proposal (`gpt5_1_boundary_hysteresis_proposal.md`)
**Assessment:** Excellent refinement and formalization.
- **Pros:**
    - Explicitly defines the "Demote Zone" and the three-zone behavior.
    - Tightens invariants (e.g., "Visible is always Active").
    - Clarifies JS/Native interaction rules.
- **Loophole Identified:**
    - Mentions: *"Hysteresis must never attempt to keep a wrapper alive outside bufferRange"*. 
    - **Critique:** This accepts the "Buffer Clamp" limitation rather than solving it. If `bufferRange` is tight (e.g., low memory mode), the feature silently fails. While likely fine for current configs, it creates a hidden coupling between `bufferMultiplier` and `hysteresisMargin`.

### 1.3 The "Buffer Clamp" Loophole (Common to Both)
Both proposals operate on the assumption that `demoteZone` is a subset of `bufferRange`.
- **Scenario:** `overscanRange` = [10, 20]. `bufferRange` = [10, 20]. `kDemoteHysteresis` = 1.
- **Item 21:** Exits overscan. Enters `demoteZone` (keep active).
- **Reality:** Item 21 is outside `bufferRange`. The Scheduler calculates `indicesToRemove` based on `bufferRange` and unmounts it. The activation state delta is irrelevant because the component is destroyed.
- **Impact:** Flicker persists if buffer is tight.

---

## 2. Gemini 3 Proposal: "Sticky Activation"

This proposal builds on the previous two but simplifies the logic implementation and addresses the Buffer Clamp conceptual gap.

### 2.1 Core Concept
Instead of "Delaying Demotion", we frame it as **"Sticky Activation"**.
An item remains `active` if it is in the `overscanRange` **OR** if it is in the `hysteresisMargin` *AND* was previously `active`.

### 2.2 The "Buffer Clamp" Resolution
We acknowledge that we cannot keep an item active if it is unmounted. Therefore:
**Invariant:** Hysteresis provides benefit *only* within the intersection of `demoteZone` and `bufferRange`.
**Action:** No code change needed for `bufferRange` calculation (assuming buffer > overscan), but the logic must gracefully handle the case where an item in the hysteresis zone is pruned by the buffer check.

### 2.3 Simplified Logic Flow
Instead of multiple `if/else` blocks checking ranges, we calculate a boolean `targetIsActive` for every index in the iteration loop.

**Logic for index `i` (within `bufferRange`):**

1.  **Determine Geometric State:**
    - `isVisible` = `i` in `visibleRange`
    - `inOverscan` = `i` in `overscanRange`
    - `inMargin` = `i` in `[overscanStart - k, overscanStart)` OR `(overscanEnd, overscanEnd + k]`

2.  **Determine Current/Previous State:**
    - `wasActive` = `_previousActivationMap[i] == 'active'`

3.  **Calculate Target State:**
    ```objc
    BOOL shouldBeActive = NO;
    
    if (isVisible) {
        shouldBeActive = YES; // Safety net
    } else if (inOverscan) {
        shouldBeActive = YES; // Standard promotion
    } else if (inMargin && wasActive) {
        shouldBeActive = YES; // Sticky Hysteresis
    }
    // Else: stays NO (demote to placeholder)
    ```

4.  **Emit Delta:**
    - Compare `shouldBeActive` with `wasActive`. If different, emit delta.

### 2.4 Implementation Details

**Constants:**
```objc
static const NSInteger kHysteresisMargin = 1; 
```

**Inside `requestItemsIfNeededInternal`:**

```objc
// ... loop through i in bufferRange ...

// 1. Resolve current recorded state
NSString *oldState = [_previousActivationMap objectForKey:@(i)];
BOOL wasActive = [oldState isEqualToString:@"active"];

// 2. Geometric checks
BOOL isVisible = (i >= visibleStart && i <= visibleEnd);
BOOL inOverscan = (i >= overscanStart && i <= overscanEnd);
BOOL inMargin = (i >= (overscanStart - kHysteresisMargin) && i < overscanStart) || 
                (i > overscanEnd && i <= (overscanEnd + kHysteresisMargin));

// 3. Determine Target State
BOOL targetActive = NO;
if (isVisible || inOverscan) {
    targetActive = YES;
} else if (inMargin && wasActive) {
    targetActive = YES; // Keep active (Hysteresis)
}

// 4. Update Map & Prepare Delta
NSString *newState = targetActive ? @"active" : @"placeholder";

if (!oldState || ![oldState isEqualToString:newState]) {
    activationMapDelta[@(i)] = newState;
    // Log if hysteresis is saving an item
    if (inMargin && targetActive) {
        // Debug log: "Sticky active: index %d"
    }
}
```

### 2.5 Why this is better
1.  **Readability:** The boolean logic `(inOverscan || (inMargin && wasActive))` is instantly understandable as "stickiness".
2.  **Robustness:** It handles all edge cases (fast scroll, entering from outside, leaving overscan) uniformly.
3.  **Safety:** Explicitly checks `isVisible` as a hard override.

### 2.6 Rollback & Configuration
- Set `kHysteresisMargin = 0` to disable. Logic reduces to `(inOverscan)` which is the standard behavior.

---

## 3. Plan of Action

1.  **Modify `SmartCollectionViewScheduler.m`**:
    - Add `kHysteresisMargin = 1`.
    - Refactor the activation logic inside the loop in `requestItemsIfNeededInternal` to use the "Sticky Activation" boolean flow.
2.  **Verify**:
    - Build Release.
    - Test on Device.
    - Check for edge flickers.

