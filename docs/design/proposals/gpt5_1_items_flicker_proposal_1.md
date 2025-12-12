## Intermittent Item Flicker During Scroll

**Author:** GPT‑5.1  
**Date:** December 11, 2025  
**Status:** Proposal  

---

## 1. Problem Restatement

**Symptom:**  
While horizontally scrolling, items that are already in the visible range intermittently disappear and then reappear at the **same position**. This happens **during scroll**, not while idle, and:

- There is **no visible left/right shift** of items when they reappear (no layout correction jump).
- No placeholder cells are visible at those positions during the flicker.
- Layout for items to the **left of the visible range** has already been computed; those items have a stable measured width and should continue to reserve space even if they are demoted or unmounted.
- Native logs indicate that **visible/buffer ranges themselves flicker** intermittently while scrolling.

**Key implication:**  
The disappearance/reappearance is almost certainly a **mount/unmount cycle** of React children while the underlying layout geometry remains unchanged. The problem is in the **virtualization / range propagation pipeline**, not in the actual frame calculation for already‑measured items.

---

## 2. Constraints & Observations

- **Horizontal-only POC:**  
  Layout logic today is specialized for horizontal scrolling in `performFullLayoutRecompute`. All reasoning here assumes a horizontal list/grid.

- **Lazy/Incremental Layout:**  
  Items are measured as they enter overscan/visible ranges. Once an item’s width is known:
  - That width is cached in layout data.
  - Even if the item is later demoted to a lightweight placeholder or unmounted, the layout engine should **continue to reserve that width**.
  - Therefore, if a visible item disappears and comes back **without any lateral movement**, the underlying layout cache is likely intact.

- **Placeholders not visible:**  
  The user does **not** see placeholders on screen when flicker occurs, suggesting:
  - Either JS unmounts the React child and the native wrapper is fully removed from the hierarchy, or
  - The native wrapper remains but has no content / is hidden, in a way that does not manifest as a placeholder UI.

- **No visible layout shift:**  
  Neighboring items do not shift left or right when the flicker happens:
  - This strongly suggests that item frames and cumulative offsets are stable across the flicker frame.
  - The flickered item’s frame likely remains reserved in native layout; what changes is whether there is **a React child mounted in that slot**.

- **Visible/buffer ranges flicker:**  
  There is existing evidence (logs) that **visibleRange/bufferRange themselves are intermittently unstable** during scroll. That instability is the most likely trigger for the mount/unmount behavior in JS.

---

## 3. Hypothesis: Range Pipeline Instability, Not Layout Instability

We can model the pipeline as:

\[
scrollOffset \rightarrow native\ layout\ &\ visibleRange \rightarrow bufferRange \rightarrow JS\ virtualization \rightarrow mounted\ React\ items
\]

The symptom profile suggests:

- The **layout** part of the pipeline is stable once items have been measured.
- The **range propagation** part of the pipeline (visible/buffer ranges and JS interpretation) is intermittently unstable, causing **transient removal of visible indices** from the “should be mounted” set.

### 3.1 Native-side hypotheses

- **H1: Transient native range drop despite safe‑range guard.**  
  Even with the “safe range” / stale‑while‑recompute guard (see `gemini3_safe_range_calculation_proposal_1`), there may still be conditions where:
  - The scheduler briefly computes a range that **no longer includes some currently visible indices** (e.g., due to timing of incremental layout recomputes, binary search edge conditions, or scroll offset noise).
  - The range then recovers on the next tick.
  - JS receives both updates and dutifully unmounts then remounts those indices without any frame change, causing the observed blink.

- **H2: Jitter at buffer boundaries.**  
  Visible items near the **inner edge of the buffer** could be repeatedly crossing in and out of `bufferRange` due to:
  - Slight fluctuations in computed scroll offset or viewport size.
  - Off‑by‑one or `<` vs `<=` conditions in the inclusion test.
  - An overly tight buffer where a small numeric change in offset is enough to prune and then immediately re‑add an index on the next frame.

### 3.2 JS-side hypotheses

- **H3: JS virtualization “snap-back” logic.**  
  Even if native `bufferRange` is mostly stable, the JS layer may:
  - Apply its own overscan logic or “priority bucket” sampling based on range + scroll direction.
  - Occasionally **reset** to a narrower, “just visible” range (e.g., after some internal condition), temporarily excluding indices that are technically still in the native buffer.
  - This would still manifest as mounted indices briefly dropping out, then being re-added when the JS logic resynchronizes with the native range.

- **H4: Mount/unmount race with out-of-order range updates.**  
  If update `N` (range R1) and update `N+1` (range R2) arrive in JS out of order or are processed with some asynchronous delay:
  - JS may apply a **smaller** or “older” range after already applying a larger range.
  - Then quickly apply a larger or corrected range again.
  - The React tree will reflect these intermediate unmount/remount transitions as visible flickers, even if native has already moved on.

### 3.3 Less likely, but worth ruling out

- **H5: Key/identity instability.**  
  If React keys are derived from indices but the underlying data mutates or reorders, React may:
  - Unmount a child and mount a “new” child at the same slot with the same visual shape but different identity.
  - To the eye, this looks like a flicker with no movement.
  This is likely **not** the primary root cause here, but we should verify that:
  - Keys are stable and based on item identity, not transient position.
  - No data reordering is happening in the same frame as these range updates.

---

## 4. Desired Invariants

To remove this class of flicker, we want stronger guarantees across the range and virtualization pipeline.

- **Invariant 1 – No unjustified eviction of visible items:**  
  Once an index is in the **visible range**, it must not be removed from the **“must remain mounted” set** until it is safely outside the viewport plus a configurable margin (hysteresis).

- **Invariant 2 – Range monotonicity with hysteresis:**  
  As you scroll in one direction, `visibleRange` and `bufferRange` should evolve **monotonically** with respect to that direction (aside from explicit jumps and user‑initiated seeks). Small fluctuations in offset or layout recompute should **not** cause indices to repeatedly cross boundaries.

- **Invariant 3 – Stale‑while‑recompute for both visible and buffer ranges:**  
  If layout data is in flux or incomplete, the system must prefer:
  - Keeping the **last known good range** (visible + buffer),
  - Over emitting a narrower or “default” range that would prune currently visible items.

- **Invariant 4 – JS alignment with native intent:**  
  JS virtualization must treat the native `bufferRange` (modulo a safety margin) as the **upper bound** for unmount decisions:
  - JS may choose to mount **more** items (for debug or extra safety), but
  - It should not unmount items that both:
    1. Are within native buffer, and  
    2. Are known to be in or near the visible range.

---

## 5. Proposed Approach: Range & Mount Stability Layer

The core idea is to introduce an explicit **stability layer** around range computation and interpretation, with strong observability. This layer should:

1. Make native **range emissions** more conservative and monotonic.
2. Make JS **mount/unmount decisions** stickier, with hysteresis and debouncing.
3. Provide **rich telemetry** that can pinpoint where in the pipeline an index was lost.

### 5.1 Native: Range Stability & Sanity Checks

**5.1.1 Strengthen “safe range” into a general stability guard**

Building on the existing “stale‑while‑recompute” protection for `[0, N]` resets:

- Treat **sudden range shrink or jump** as suspicious when:
  - The scrolled offset indicates we are deep in the list, and
  - Newly computed `visibleRange` or `bufferRange` would drop indices that:
    - Were recently visible, and
    - Have not clearly exited the viewport by more than a hysteresis margin.

- In such cases:
  - Prefer **reusing the last known good range** over emitting the new computed range.
  - Log a warning with detailed context (scroll offset, previous vs new range, indices that would be dropped).

**5.1.2 Hysteresis boundaries**

- For each direction (left/right), define:
  - A **“mount boundary”** where an index becomes eligible to be added to buffer (e.g., when its frame is within viewport + outerOverscan).
  - An **“eviction boundary”** that is **stricter** (farther away) than the mount boundary.

- This prevents “chattering” at the boundaries:
  - An index only leaves buffer when it has moved beyond the eviction boundary.
  - Once evicted, it will not immediately re-enter unless it truly re-approaches the viewport.

**5.1.3 Range sequence numbers and reason codes**

- Tag each `visibleRange`/`bufferRange` emission with:
  - A **monotonic sequence ID**.
  - A **reason code** (e.g., `scroll`, `layoutRecompute`, `safeGuardApplied`, `fallback`, `hysteresisEviction`, etc.).

- This enables:
  - Clear correlation between native emissions and JS handling.
  - Detection of out‑of‑order deliveries or frames where JS applied a regressive range.

### 5.2 JS: Mount Stability & Hysteresis

On the JS side, we can introduce a thin **mount controller** that sits between:

1. The raw native `bufferRange` updates (plus metadata), and  
2. The actual set of indices we ask React to render.

**5.2.1 Sticky mount set**

- Maintain an internal set `mountedIndices`:
  - On each new native bufferRange:
    - **Add** any indices that newly enter buffer (subject to overscan rules).
    - **Do not immediately remove** indices that leave buffer; instead:
      - Mark them as **“pending eviction”** with a timestamp and reason.

- Apply eviction only when:
  - The index has been outside buffer for **at least N milliseconds** *or*  
  - Native explicitly marks it as far beyond the eviction boundary (based on metadata).

This time‑ or distance‑based hysteresis makes flicker much less likely for items near the viewport.

**5.2.2 Alignment with visible range**

- Treat indices in current **visibleRange** specially:
  - They are never candidates for immediate eviction, regardless of bufferRange.
  - Even if a bug or transient inconsistency makes them fall out of `bufferRange`, keep them in `mountedIndices` until:
    - A consistent state is re‑established, and
    - We are certain they have left the viewport by more than a margin.

**5.2.3 Key and identity validation**

- Ensure:
  - Keys are derived from stable item identity (ID) rather than index alone, where possible.
  - The data source is not mutating/reordering in ways that would cause React to transiently unmount and remount visually identical children.

While this is likely not the main issue, it is a low-cost sanity check that avoids unrelated flickers.

---

## 6. Observability & Debuggability Plan

Given the complexity of the pipeline, robust observability is critical.

### 6.1 Native instrumentation

- For each range emission (visible + buffer), log:
  - `seqId`, `scrollOffset`, `scrollVelocity`.
  - `visibleRange`, `bufferRange`.
  - Lists of **added** and **removed** indices relative to the previous emission.
  - `reasonCode` (scroll, layout recompute, guard triggered, etc.).

- Add **structured logs** (ideally machine‑parseable) rather than only human‑oriented strings, so we can:
  - Correlate events over time.
  - Post‑process traces and graph index lifetimes.

### 6.2 JS instrumentation

- On JS mount/unmount of each item, log:
  - `index`, React key, and timestamp.
  - Current `seqId` and `bufferRange` as seen by JS.
  - Whether the index was in `visibleRange` at that moment.

- Detect and flag **flicker candidates** in dev builds:
  - If an index is unmounted and then remounted within a small time window (e.g., \< 200ms) *without a visible range jump*, emit a **“flicker event”** log with a back-reference to recent range updates.

### 6.3 Debug UI overlay (dev mode)

- Provide an optional debug overlay that, for the current viewport:
  - Draws each item’s index and state (e.g., color or badge for `mounted`, `pendingEviction`, `demoted`, etc.).
  - Shows current `visibleRange` and `bufferRange`.
  - Optionally traces the lifetime of a chosen index over a few seconds (enter buffer, enter visible, pending eviction, evicted).

This visual tooling should make it immediately obvious **which layer** is responsible when an item disappears.

---

## 7. Investigation & Hardening Plan

**Step 1 – Instrument only (no behavior changes).**

- Add the native and JS logs described above, gated behind a debug flag.
- Reproduce the flicker and capture:
  - Native range sequences.
  - JS mount/unmount events.
  - Any detected flicker events (same index unmounted/remounted quickly).

Goal: Determine whether:

- Visible indices are being **dropped by native** from `bufferRange`, or  
- Native ranges are stable and **JS is misinterpreting** or over‑pruning, or  
- There is a **race/out‑of‑order** sequence between the two.

**Step 2 – Fix the offending layer first.**

- If native is at fault:
  - Tighten the stability guard and hysteresis at the range computation level.
  - Ensure that visible indices cannot be dropped unless they are well outside the viewport + margin.

- If JS is at fault:
  - Introduce the sticky `mountedIndices` set with time‑based or distance‑based hysteresis.
  - Make sure JS never unmounts anything still inside native `bufferRange` unless explicitly required.

**Step 3 – Add hysteresis end‑to‑end.**

- Once the primary bug is resolved, introduce conservative hysteresis on both:
  - Native boundary calculations, and
  - JS mount decisions.

The goal is to make **occasional transient inconsistencies harmless**, so even if they occur in rare edge cases, the user never perceives them as flicker.

---

## 8. Trade‑offs & Non‑Functional Considerations

- **Performance:**
  - Hysteresis and slightly stickier ranges may keep a few extra items mounted near the viewport.
  - This is an acceptable trade‑off if:
    - The number of extra items is bounded, and
    - It significantly reduces user‑visible flicker.

- **Memory:**
  - A slightly larger active set (mounted or pending eviction) increases memory usage somewhat.
  - We can expose configuration knobs (e.g., max extra items, time window) and ensure defaults are safe for typical list sizes.

- **Complexity vs. Debuggability:**
  - The added stability layer introduces more logic, but:
    - The structured logging, sequence IDs, and reason codes make debugging easier.
    - Clear invariants and documented hysteresis behavior improve maintainability.

- **Future Layout Types:**
  - The concepts of:
    - Range stability,
    - Hysteresis, and
    - Sticky mount sets
  - Are layout‑agnostic and will extend cleanly to future vertical lists and grids, consistent with the goals in `FUTURE_TODOS.md`.

---

## 9. Summary

The observed “blink without movement” during scroll is best explained by **intermittent instability in the visible/buffer range pipeline** rather than by layout bugs.  
By adding a dedicated **range & mount stability layer**—with stronger invariants, hysteresis, and rich observability—we can eliminate this class of flicker and establish a robust foundation that generalizes to future layouts and more aggressive virtualization strategies.


