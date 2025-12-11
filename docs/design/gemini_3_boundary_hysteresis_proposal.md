# Boundary Hysteresis – Comparative Analysis & Final Proposal

**Author:** Gemini 3  
**Date:** December 10, 2025  
**Status:** Design Proposal & Critique

---

## 1. Comparative Critique

### 1.1 Critique of `opus4_5_boundary_hysteresis_proposal.md`

**Strengths:**
- **Simplicity:** Introduces the core concept of "Demote-Only" hysteresis, fixing the bidirectional blocking issue of previous attempts.
- **Safety:** Adds the critical "Never demote visible items" guard.

**Loopholes:**
- **The "Undefined Entry" Problem:** The logic `} else if (i < overscanStart || i > overscanEnd) { // Keep current state }` assumes a valid current state exists. If a new item enters the `bufferRange` and lands directly in the hysteresis zone (e.g., via fast scroll or initial load), its "previous state" is `nil`. "Keeping state" results in no instruction sent to JS. JS defaults might be `active` or `placeholder`, leading to unpredictable behavior or "ghost" items that exist but aren't explicitly managed.
- **Implicit Logic:** The logic flow is slightly scattered (if outside demote zone -> demote; else if outside overscan -> keep). It's harder to reason about the default case.

### 1.2 Critique of `gpt5_1_boundary_hysteresis_proposal.md`

**Strengths:**
- **Invariants:** Clearly defines the zones (`visible`, `overscan`, `demoteZone`).
- **Clarified Interaction:** Explicitly discusses the JS/Native contract regarding `bufferRange`.
- **Three-Zone Model:** Conceptualizes the behavior well.

**Loopholes:**
- **Persists the "Keep State" Ambiguity:** Zone 3 is defined as "keep previous state". Like Opus 4.5, it doesn't explicitly define the behavior for *new* items entering this zone. If `previousState` is `nil`, keeping it `nil` means we rely on JS default behavior, which is fragile.
- **Complexity:** The proposal adds good theoretical rigour but the implementation notes mirror Opus's logic without addressing the "new item" edge case explicitly in code structure.

---

## 2. Refined Proposal: "Sticky Active" State

This proposal builds on the previous two but strictly defines Hysteresis as a **conditional promotion** (Stickiness) rather than just "delaying demotion". This solves the "Undefined Entry" loophole.

### 2.1 Core Logic: The "Sticky" Rules

Instead of thinking about "when to demote", we define the state based on position and history:

1.  **Base Rule:**
    -   Inside **Overscan**: `ACTIVE`
    -   Outside **Overscan** (but in Buffer): `PLACEHOLDER`

2.  **Hysteresis Override ("Stickiness"):**
    -   If the Base Rule says `PLACEHOLDER`, check if we should **override** it to `ACTIVE`.
    -   **Override Condition:** Item is inside **Hysteresis Margin** AND was **Previously Active**.

### 2.2 Truth Table

| Zone | Previous State | Resulting State | Reason |
| :--- | :--- | :--- | :--- |
| **Overscan/Visible** | (Any) | **ACTIVE** | Base Rule (Immediate Promotion) |
| **Margin** | `ACTIVE` | **ACTIVE** | **Stickiness Applied** (Hysteresis) |
| **Margin** | `PLACEHOLDER` / `NIL` | **PLACEHOLDER** | No Stickiness (New item or already placeholder) |
| **Outside Margin** | (Any) | **PLACEHOLDER** | Base Rule (Demotion) |

*Note: `NIL` represents a new item entering the buffer.*

### 2.3 Why this fixes the loopholes

-   **New Items (NIL):** If a new item enters the margin, `Previous State` is `nil`. It falls through to `PLACEHOLDER`. This is correct—we don't want to eagerly activate items that just barely grazed the buffer edge; we only want to *keep* items active that were already there.
-   **Explicit Defaults:** There is no "do nothing" branch. Every item in the buffer gets an explicit calculated state.

---

## 3. Implementation Design

**File:** `SmartCollectionViewScheduler.m`  
**Method:** `requestItemsIfNeededInternal`

### 3.1 Constants

```objc
static const NSInteger kHysteresisMargin = 1; // Keep 1 item active after it leaves overscan
```

### 3.2 Logic Flow

```objc
// Iterate through all indices that need to be in the buffer
for (NSInteger i = bufferStart; i <= bufferEnd; i++) {
    
    // 1. Determine Base State (Geometric)
    BOOL inOverscan = (i >= overscanStart && i <= overscanEnd);
    BOOL inVisible = (i >= visibleStart && i <= visibleEnd);
    NSString *targetState = (inOverscan || inVisible) ? @"active" : @"placeholder";
    
    // 2. Apply Stickiness (Hysteresis)
    // Only applies if we calculated 'placeholder' but might want to keep it 'active'
    if ([targetState isEqualToString:@"placeholder"]) {
        NSInteger marginStart = MAX(0, overscanStart - kHysteresisMargin);
        NSInteger marginEnd = MIN(self.owner.totalItemCount - 1, overscanEnd + kHysteresisMargin);
        
        BOOL inMargin = (i >= marginStart && i <= marginEnd);
        NSString *previousState = _previousActivationMap[@(i)];
        BOOL wasActive = [previousState isEqualToString:@"active"];
        
        if (inMargin && wasActive) {
            targetState = @"active"; // Override: Stickiness applied
            SCVLog(@"🧲 Stickiness: Keeping index %ld active in margin", (long)i);
        }
    }
    
    // 3. Update Delta
    NSNumber *indexKey = @(i);
    NSString *oldState = _previousActivationMap[indexKey];
    
    // Only add to delta if state changed (or is new)
    if (![targetState isEqualToString:oldState]) {
        activationMapDelta[indexKey] = targetState;
    }
    
    // Update local source of truth immediately for next frame's comparison
    nextActivationMap[indexKey] = targetState;
}
```

### 3.3 Safety & Cleanup

-   **Cleanup:** The loop above iterates `bufferRange`. We still need the standard logic to Identify `indicesToRemove` (items that were in previous buffer but are not in current buffer) and send them to JS for unmounting.
-   **Visible Guard:** The `inVisible` check in Step 1 ensures visible items are **always** active, acting as the hard safety net.

---

## 4. Rollback & Verification

### 4.1 Rollback
Set `kHysteresisMargin = 0`. The logic naturally degrades to standard overscan behavior (Stickiness condition `inMargin` becomes effectively false for items outside overscan).

### 4.2 Verification Plan
1.  **Launch:** Ensure items populate.
2.  **Slow Scroll:** Watch edge items. When scrolling an item *just* out of view (into margin):
    -   It should remain `active` (View hierarchy exists).
    -   Scroll further (out of margin): It should switch to `placeholder` (View hierarchy removed, empty wrapper remains).
3.  **Fast Scroll:** Ensure new items entering buffer (even in margin) start as `active` only if they hit overscan, or `placeholder` if they land in margin without hitting overscan (correctly lazy).

This design provides the most deterministic behavior state machine.

