# Items Flicker – Consolidated Final Proposal

**Author:** GPT‑5.1  
**Date:** December 11, 2025  
**Status:** Final proposal  

---

## 1) Quick critique of prior proposals

- **gpt5_1_items_flicker_proposal_1:** Strong invariants + observability, but no concrete gating on emission frequency or redundant native layout work; JS sticky-mount idea is undeclared in terms of limits/config and could inflate memory if not bounded.
- **opus4_5_visible_item_flicker_proposal_1:** Useful emphasis on update storms and redundant `setFrame:` calls, yet it assumes items stay mounted (contradicts native/JS range flicker evidence) and risks starving prefetch if emission is suppressed whenever visible items are stable. CATransaction blanket disable could mask real layout bugs.
- **gemini3_safe_range_calculation_proposal_1:** Essential stale-while-recompute guard but narrow: only covers catastrophic `[0, N]` fallback, not boundary jitter or JS-side pruning; thresholds and logging are underspecified.

---

## 2) Context & guardrails

- Horizontal-only POC; layout hardcoded in `performFullLayoutRecompute` (see FUTURE_TODOS.md for future layouts).
- Goal: eliminate mid-scroll blink where items reappear in the same position (implies mount/unmount or redraw without layout shift).
- Keep memory uplift bounded; avoid complicating view recycling roadmap.

---

## 3) Final approach (layered, measurable)

### 3.1 Instrument first (no behavior change)
- Add structured native logs per range emission: `seqId`, `reasonCode`, `scrollOffset`, `visibleRange`, `bufferRange`, added/removed indices.
- Add JS logs on mount/unmount with `seqId` + whether index was in `visibleRange`; flag <200ms unmount/remount as a flicker event.
- Optional debug overlay to visualize `visibleRange`, `bufferRange`, `mounted`, and `pendingEviction`.

### 3.2 Native stability & efficiency
- **Safe-range guard (stale-while-recompute):** If scrolled past a threshold and a computed range collapses to the head (e.g., `[0, N]`), reuse last-good ranges and log `reasonCode=safeGuardApplied`.
- **Hysteresis boundaries:** Distinct mount vs eviction margins per direction; only evict when past the wider eviction bound.
- **Emission gating:** Emit only when (a) visible indices change state or (b) new items are needed. Overscan jitter alone should not emit.
- **Sequence/ordering:** Attach monotonic `seqId` to every emission to catch out-of-order delivery.
- **Redundant layout suppression:** Guard `setFrame:`/layout writes with equality checks; avoid `setNeedsLayout`/`layoutIfNeeded` churn during scroll.
- **Implicit animations off during scroll handlers:** Wrap scroll callbacks in a CATransaction with `setDisableActions:YES` (dev-flagged) to prevent compositor thrash.

### 3.3 JS mount stability & render minimization
- **Sticky mounted set with hysteresis:** Maintain `mountedIndices`; add immediately on buffer entry; mark for eviction when exiting buffer and evict only after (a) distance beyond eviction bound **or** (b) time > configurable ms. Never evict indices currently in `visibleRange`.
- **Upper-bound rule:** JS must not unmount anything still inside native `bufferRange` unless explicitly forced (e.g., memory pressure debug flag).
- **Coalesced state:** Collapse `renderedIndices`/activation into a single transition; derive activation from refs instead of separate state to cut renders.
- **Key stability check:** Ensure keys are item-identity based; audit data mutations near scroll.
- **Out-of-order protection:** Ignore stale emissions whose `seqId` < last applied.

### 3.4 Update rate control
- Throttle native emissions under high velocity (max once every 2–3 frames) while honoring the invariants above; rely on cached ranges during rapid scroll.

---

## 4) Rollout plan

1) **Instrumentation-only pass** (native + JS logs, `seqId`, reason codes, flicker detector) and reproduce.
2) **Safety nets on native**: safe-range guard + emission gating + hysteresis + redundant layout suppression (feature-flagged).
3) **JS sticky mount + coalesced render** behind a flag; enforce upper-bound rule and `seqId` ordering.
4) **Velocity-based throttling** if flicker correlates with update storms after steps 2–3.
5) **Tighten defaults** (hysteresis distances, eviction delay) once traces show stability; keep knobs configurable for future vertical/grids.

---

## 5) Success criteria

- Zero mid-scroll blinks of visible items in test runs.
- No regression to catastrophic `[0, N]` fallbacks while scrolled.
- Render count stable; native emission rate drops when no visible state changes.
- Extra mounted items remain bounded (configurable) with acceptable memory.

---

## 6) Notes for future layouts

The stability layer (safe-range, hysteresis, sticky-mount, seqId/ordering) is layout-agnostic and should be factored so future vertical/grids plug into the same guards without duplicating logic.

