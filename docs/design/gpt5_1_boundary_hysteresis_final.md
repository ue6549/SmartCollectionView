# Boundary Hysteresis – Final Consolidated Proposal

**Author:** GPT‑5.1  
**Date:** December 10, 2025  
**Status:** Final Proposal (design only; no implementation yet)

---

## 1) Quick critique of the three proposals

### Opus 4.5 (`opus4_5_boundary_hysteresis_proposal.md`)
- **Strengths:** Correctly chooses demote‑only hysteresis; promotion stays immediate. Places hysteresis at the activation decision layer (not in range computation). Hard guard: never demote visible items. Simple item‑count margin.
- **Gaps/Risks:** Logic is a bit brittle (nested conditionals). Does not explicitly call out the “buffer clamp” issue (if `bufferRange == overscanRange`, the hysteresis zone lies outside buffer and is moot). Less explicit about JS/native state alignment.

### GPT‑5.1 (`gpt5_1_boundary_hysteresis_proposal.md`)
- **Strengths:** Formalizes the three zones (visible/overscan → active; hysteresis margin → keep state; outside → demote). Tightens invariants and JS/native interaction; keeps ranges pure and only damps activation changes. Easy rollback via margin=0.
- **Gaps/Risks:** Accepts the buffer clamp as a given (“don’t keep wrappers outside buffer”) rather than highlighting when hysteresis provides no benefit if buffer is too tight.

### Gemini 3 (`gemini3_boundary_hysteresis_proposal.md`)
- **Strengths:** Recasts the idea as “Sticky Activation” with a clean boolean: `active if (visible) or (overscan) or (margin && wasActive)`. Explicitly names the buffer‑clamp limitation and frames hysteresis as helpful only within `bufferRange ∩ demoteZone`. Very readable guard ordering.
- **Gaps/Risks:** Still item‑count based (pixel variability isn’t addressed, though acceptable for now). Doesn’t adjust buffer sizing dynamically; relies on existing buffer to be wider than overscan. Like others, depends on `_previousActivationMap` staying in sync.

**Shared loophole:** Hysteresis only helps if the hysteresis margin sits inside `bufferRange`. If buffer == overscan, items in the margin are pruned anyway, so hysteresis has no effect. The proposals note this implicitly (Gemini) or not at all (Opus, GPT‑5.1), but none change buffer sizing. For our current horizontal list, buffer > overscan, so this is acceptable; just document the invariant.

---

## 2) Final consolidated proposal

Keep the proven pieces, adopt the clearer “sticky activation” expression, and make invariants explicit.

### 2.1 Goals and invariants
1) Reduce activation flip rate near overscan boundaries without introducing blanks.  
2) Never demote visible items; promotion is always immediate.  
3) Do not alter range computation; only damp activation transitions.  
4) Hysteresis is only effective inside `bufferRange`; we assume `bufferRange` ⊃ `overscanRange`.  
5) JS keeps wrappers for all indices in `bufferRange` and prunes only outside `bufferRange`.

### 2.2 Zones (per frame / scheduler evaluation)
- `visibleRange = [vStart, vEnd]`
- `overscanRange = [oStart, oEnd]`
- `bufferRange = [bStart, bEnd]` (superset of overscan)
- `kHysteresisMarginItems` (integer ≥ 0)
- `margin zone`: `[oStart - k, oStart)` and `(oEnd, oEnd + k]` (clamped to 0..itemCount-1)

### 2.3 Sticky Activation rule (demote‑only hysteresis)
For each index `i` that is within `bufferRange`:

1. Resolve previous state: `wasActive = (_previousActivationMap[i] == "active")`.
2. Geometric flags:  
   - `isVisible = i ∈ visibleRange`  
   - `inOverscan = i ∈ overscanRange`  
   - `inMargin = i ∈ margin zone`  
3. Target state:
```objc
BOOL targetActive = NO;
if (isVisible || inOverscan) {
    targetActive = YES;           // Safety + promotion
} else if (inMargin && wasActive) {
    targetActive = YES;           // Sticky hysteresis on demotion
}
// else demote to placeholder
```
4. Emit delta if `targetActive` differs from recorded state. Update `_previousActivationMap` from the final map sent.
5. If an index is outside `bufferRange`, pruning is governed solely by buffer logic; hysteresis does not try to keep it alive.

### 2.4 Constants and rollback
- Start with `kHysteresisMarginItems = 1`. Increase to 2 only if needed.  
- Rollback by setting `kHysteresisMarginItems = 0` (reverts to current behaviour).

### 2.5 Logging (debug builds only)
- Log when an index is kept active via hysteresis (in margin && wasActive).  
- Keep logs minimal to avoid re‑introducing noise we just disabled for profiling.

### 2.6 Testing checklist
- Launch: no blanks.  
- Slow scroll across boundaries: edge items do not flicker.  
- Fast scroll + direction changes: items still appear (promotion intact).  
- Verify count of `active` indices does not explode; margin=1 should keep this modest.  
- Confirm behaviour on device, Release build (to rule out simulator artifacts).

---

## 3) Why this should work (and avoid past failures)
1) Promotion is always instant; no delayed entry into overscan → no edge blanks.  
2) Ranges remain pure; we only damp activation changes → no range oscillation feedback.  
3) Demotion is one‑way beyond the margin → reduces flip storms.  
4) Visible items hard‑protected → prevents the most visible failure mode.  
5) Clear contract with JS: wrappers live within buffer; hysteresis only toggles activation inside that space.  
6) Simple rollback lever and low‑noise logging make this safe to trial.

---

## 4) Note on buffer sizing
Hysteresis is only useful when `bufferRange` extends beyond `overscanRange`. If a future config tightens the buffer to equal overscan, hysteresis provides no benefit. For current horizontal list settings, buffer > overscan, so no change is needed; just keep this invariant documented.


