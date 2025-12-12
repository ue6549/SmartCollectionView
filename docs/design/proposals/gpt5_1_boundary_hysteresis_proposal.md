# Boundary Hysteresis – Refined Proposal and Critique

**Author:** GPT‑5.1  
**Date:** December 10, 2025  
**Status:** Design Proposal (no implementation yet)

---

## 1. Quick critique of `opus4_5_boundary_hysteresis_proposal.md`

### 1.1 What the proposal gets right

- **Demote‑only hysteresis**: Applying hysteresis only on demotion (active → placeholder) is the correct direction. Promotion must remain immediate to avoid blanks at the edges.
- **Applied at activation decision, not range calculation**: Keeping `visibleRange`, `overscanRange`, and `bufferRange` pure and layering hysteresis on top inside `requestItemsIfNeededInternal` is the right separation of concerns. Previous attempts that modified the range calculation itself created hard‑to‑reason feedback loops.
- **Explicit “never demote visible” rule**: Protecting the visible range first and short‑circuiting the demotion logic avoids the worst‑case failure (visible blanks) even if the hysteresis math is off.
- **Simple, item‑count–based margin**: Using `kDemoteHysteresisItems` (1–2 items) is easy to reason about and keeps the change small and debuggable.
- **Logging + fallback**: Hysteresis‑specific logs and an emergency promotion path provide observability and a safety net.

### 1.2 Loopholes / risks

1. **Hysteresis tied only to overscan, not scroll direction**
   - The proposal uses a symmetric demote zone (`overscan ± margin`) regardless of scroll direction.
   - This is mostly fine for our horizontal list, but it means items “behind” the user (on the non‑scrolling side) stay active slightly longer than strictly necessary. In practice this is acceptable, but it means hysteresis is not minimal.

2. **Interaction with JS pruning semantics**
   - Hysteresis operates on `activationMapDelta` (native → JS), assuming JS keeps wrappers for all `renderedIndices` in `bufferRange` and only prunes outside buffer.
   - If JS ever prunes aggressively (e.g., a bug or future change that removes wrappers outside overscan instead of outside buffer), demote‑only hysteresis on the native side cannot prevent flicker because the wrapper itself disappears.
   - Conclusion: the proposal is only correct under the invariant “JS never unmounts anything inside `bufferRange`,” which we must preserve.

3. **Reliance on `_previousActivationMap` being authoritative**
   - The logic uses `_previousActivationMap[indexKey]` to decide whether a demotion is needed.
   - If an earlier `activationMapDelta` was dropped or coalesced on the JS side and native doesn’t update `_previousActivationMap` consistently, we can get into a mismatch where native thinks the state is `active` while JS has already rendered a placeholder (or vice versa). This can produce one‑frame glitches that hysteresis won’t fix.

4. **Emergency activation can mask deeper bugs**
   - The “emergency promotion if in buffer but has no activation state” path is good as a last resort, but it will also hide cases where `renderedIndices` and `activationMap` diverge logically.
   - Overuse of this path will bias towards over‑activation (more views than necessary) and can re‑introduce the memory/regression issues we spent time fixing.

5. **Pixel vs. item hysteresis**
   - The margin is defined in **items**, not pixels. For highly variable item sizes, “+1 item” in one direction can be a very large or very small distance in pixels.
   - This is acceptable for now (our cards are roughly similar), but it means hysteresis behaviour may feel uneven for future layouts or heterogeneous lists.

6. **Previous hysteresis attempts failed for three main reasons**
   - **Bidirectional hysteresis**: Delaying both promotion and demotion meant some indices *never* made it to `active`, especially near range boundaries, resulting in blanks.
   - **Applied at range computation layer**: Changing `overscanRange`/`bufferRange` directly caused range oscillation and cascading changes in `requestedIndices`, which amplified flicker instead of damping it.
   - **Off‑by‑one and inclusive range bugs**: Earlier code around `demoteEndInclusive` had inclusive/exclusive mismatches, leaving items permanently outside both “keep active” and “demote” zones.
   - The new proposal explicitly avoids these, but we should be very strict about invariants and off‑by‑one handling.

Overall, the existing proposal is directionally correct and small‑surface, but it needs clearer invariants and very explicit interaction rules with JS to avoid repeating the earlier failures.

---

## 2. Refined hysteresis design (GPT‑5.1)

### 2.1 Goals and invariants

**Goals**

1. Reduce flip rate of `activationState` for indices near `overscanRange` boundaries.
2. Never introduce new blanks or regress correctness: visible items must always be `active`.
3. Keep the change small, localized, and easy to disable.

**Invariants**

1. `visibleRange` and `overscanRange` remain **pure geometric outputs** of the scheduler. Hysteresis never mutates these ranges; it only affects how we translate them into `activationMapDelta`.
2. JS keeps wrappers for all indices in `bufferRange` and only unmounts outside `bufferRange`. Hysteresis is purely about **`active` vs `placeholder`**, not whether a wrapper exists at all.
3. For every frame, if index `i ∈ visibleRange`, the activation state for `i` must be `active` in both native and JS.

### 2.2 Demote‑only hysteresis, clarified

We keep the core idea of the Opus 4.5 proposal, but make the semantics explicit and remove ambiguous cases.

**Definitions (per `requestItemsIfNeededInternal` evaluation):**

- `overscanRange = [overscanStart, overscanEnd]`
- `bufferRange = [bufferStart, bufferEnd]` (superset of overscan)
- `visibleRange = [visibleStart, visibleEnd]`
- `kDemoteHysteresisItems` (integer ≥ 0)
- `demoteZone = [demoteStart, demoteEnd]` where:  
  - `demoteStart = max(0, overscanStart - kDemoteHysteresisItems)`  
  - `demoteEnd   = min(itemCount-1, overscanEnd + kDemoteHysteresisItems)`

**Demotion rule for a given index `i` that is currently ACTIVE:**

1. If `i ∈ visibleRange`: **force `active`** (never demote), regardless of overscan.
2. Else if `i ∈ overscanRange`: **force `active`** (normal overscan semantics).
3. Else if `i ∈ demoteZone` (outside overscan but within margin): **keep previous state** (do nothing).
4. Else (i.e., `i ∉ demoteZone` and `i ∉ overscanRange`): **demote to `placeholder`**.

Promotion remains unchanged:

- If `i ∈ overscanRange` and the previous activation was not `active`, set `activationMapDelta[i] = "active"`.

This yields the intended three‑zone behaviour:

1. **Visible + overscan** → always `active`
2. **Hysteresis margin** → “stickiness” region; state is stable
3. **Outside margin** → demote to `placeholder` (if still in `bufferRange`), or eventually pruned from `renderedIndices` by JS when leaving `bufferRange`

### 2.3 Explicit interaction with JS state

To avoid logical divergence between native and JS:

1. On every emission, native must update its `_previousActivationMap` from the *final* `activationMap` that is sent, not from deltas alone.
2. JS should treat the incoming `activationMapDelta` as **authoritative** for indices in `bufferRange`, but is free to prune anything outside `bufferRange` regardless of activation.
3. Hysteresis must **never** attempt to keep a wrapper alive outside `bufferRange`; it only changes when we flip between `active` and `placeholder` *while still inside `bufferRange`*.

This ensures hysteresis affects only the “inner loop” of activation, not the higher‑level lifecycle (mount / unmount).

### 2.4 Optional pixel‑based extension (not required now)

For future heterogeneous layouts, we may want hysteresis in pixels rather than items, e.g.:

- `kDemoteHysteresisPx = viewportWidth * 0.25` (keep ~25% of viewport width beyond overscan active).

That would require mapping indices to cumulative offsets and computing “distance from nearest overscan edge”. This is more complex; for the current horizontal list with roughly similar card widths, the item‑based margin is sufficient and easier to reason about.

### 2.5 Why this version should work where earlier attempts failed

1. **Promotion stays instant**  
   - No matter what the hysteresis margin is, any index that enters `overscanRange` becomes `active` immediately. There is no delayed promotion path, so we cannot get persistent blanks at edges.

2. **Ranges remain stable; only activation changes are damped**  
   - We do not alter `visibleRange`, `overscanRange`, or `bufferRange`, so the scheduler’s geometric behaviour (and `requestedIndices`) stays unchanged. Hysteresis only changes whether we emit `"placeholder"` vs keeping `"active"` for indices just outside overscan.

3. **Demotion is monotonic beyond the margin**  
   - Once an index crosses beyond `demoteEnd` (or before `demoteStart`), it is a simple one‑way transition: `active → placeholder`. As long as scroll direction doesn’t oscillate rapidly back across the demote zone, we avoid high‑frequency flip storms.

4. **Visible range is hard‑protected**  
   - Even if hysteresis calculations are wrong, visible items are always forced to `active`. This directly prevents the most user‑visible failure mode encountered in previous attempts (seeing placeholders where cards should be).

5. **No feedback into JS range decisions**  
   - JS still receives the same `requestedIndices` for `renderedIndices`. Hysteresis only affects `activationMapDelta`, so we cannot accidentally starve JS of items to render.

6. **Easy rollback**  
   - Setting `kDemoteHysteresisItems = 0` reverts to current behaviour without touching any other logic, which makes experimentation safe.

---

## 3. Implementation notes (for when we do code changes)

> These are *design* notes only, per your “no code changes” instruction.

1. **Add constant**  
   - Define `static const NSInteger kDemoteHysteresisItems = 1;` near other scheduler constants.

2. **Guard ordering in `requestItemsIfNeededInternal`**
   - Always evaluate guards in this order for each index `i`:
     1. `visibleRange` check (force `active`)  
     2. `overscanRange` check (force `active`)  
     3. `demoteZone` check (keep previous state)  
     4. Else → demote

3. **Keep logging minimal but targeted**
   - Add a single conditional block (e.g., `HYSTERESIS_DEBUG`) that logs when:
     - An index is in the hysteresis zone and we keep its state
     - An index is demoted outside the zone
   - This avoids re‑introducing log noise we just turned off for profiling.

4. **Testing scenarios**
   - Slow scroll across boundaries in both directions, verify no flicker at edges.
   - Fast scroll with quick direction changes, check that items still appear (promotion intact).
   - Confirm that the number of `"active"` indices doesn’t explode (margin too large) by adding a one‑line counter in debug builds.

---

## 4. Summary

- The original Opus 4.5 proposal is conceptually sound: **demote‑only hysteresis on activation state**, applied at the scheduler emission layer, is the right place to tackle boundary flicker.
- The refined design here tightens the invariants, clarifies JS/native interaction, and explicitly guards against the main failure modes of earlier attempts (delayed promotion, mutated ranges, off‑by‑one errors).
- When we’re ready to implement, we can start with `kDemoteHysteresisItems = 1`, minimal logging, and a strict test checklist, with an instant rollback by setting the margin to 0 if behaviour regresses.


