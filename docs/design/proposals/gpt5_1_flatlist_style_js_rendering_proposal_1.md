## Proposal: FlatList-Style JS Rendering & Single Overscan Window

**Author:** GPT-5.1  
**Date:** 2025-12-12  
**Status:** Draft  
**Related Issues:** Intermittent item flicker, JS/Native range pipeline complexity, shadow buffer design

---

## 1. Context & Goals

You originally designed a three-layer windowing model:

1. **Visible range** – items the user can currently see.  
2. **Overscan range** – extra items around the viewport to hide mount latency.  
3. **Shadow buffer range** – a larger “pre-render” window where:
   - JS would create shadow nodes and full views,
   - Native layout would run,
   - But only a tighter overscan subset would actually be **mounted** into the scroll container.

The intent was:

- **Memory/CPU savings:** Only overscan range would be fully mounted, while shadow-buffer views would be prepared “just in time”.  
- **Fast scroll response:** As you scroll into the shadow buffer, items would already exist and could be mounted cheaply.  
- **Future expansion:** Keep more views alive (AsyncDisplayKit-style) and eventually add recycling.

However, through iterations and flicker debugging:

- JS currently **only builds children for “active” items**, and uses **placeholder vs active** state for visual behavior.
- The shadow buffer no longer manifests as “real pre-created views”; the extra ranges mostly add complexity to the decision flow.
- Our logs show:
  - No catastrophic visibleRange resets or buffer thrash,
  - No JS repeatedly dropping visible indices,
  - But intermittent forward-edge pop-ins and an overall heavy, noisy pipeline.

**Goal of this proposal:**  
Simplify the JS behavior to something much closer to **FlatList / VirtualizedList**, using a **single overscan window** for both “rendered” and “mounted” sets, with boundary hysteresis to avoid chattering. Defer the advanced shadow-buffer / AsyncDisplayKit behavior until after the core pipeline is rock solid.

---

## 2. Simplification: One Window + Hysteresis

### 2.1 Conceptual model

Replace the current “visible + overscan + shadow buffer + sticky JS mount set” with:

- A **single primary window** coming from native:
  - Call it `renderWindow = [start, end]` (conceptually your current overscan).  
  - Native is responsible for computing it with its own hysteresis and safety guards.
- A small, **configurable JS hysteresis margin**:
  - `jsMargin` is a **SmartCollectionView prop** (e.g. `jsOverscanMargin`),
  - It is an integer number of items on each side of `renderWindow`,
  - It is intended to be small (0–2) and is used only to avoid rapid mount/unmount when the window moves by 1–2 indices.

JS then maintains:

- **`renderedIndices`** – exactly the indices in `renderWindow` ± `jsMargin` (clipped to `[0, itemCount)`).
- **No separate “sticky" mounted set that can diverge from native buffer.**
- **No independent JS notion of “buffer vs overscan vs shadow buffer”.**

The pipeline becomes:

visibleRange, bufferRange (native) → renderWindow (native→JS) → renderedIndices (JS) → React tree

with **one** window controlling both “rendered” and “mounted” semantics.

### 2.2 What this drops (for now)

- JS-side “shadow buffer” logic that:
  - Keeps a larger sticky set alive regardless of native buffer,
  - Forces JS to manage its own eviction and hysteresis independent of native.
- Placeholder/active as a core concern:
  - In this simplified phase, **we do not use placeholders at all** in the core SCV component.
  - If a consumer wants skeletons/shimmers, they can render them **inside their row component** using normal React patterns, not via SCV-specific placeholder state.
- The idea that JS always renders up to the shadow buffer size while only mounting overscan:
  - That optimization is meaningful, but only once the core behavior is stable and we can see its net benefit vs complexity.

---

## 3. JS Behavior: FlatList/VirtualizedList-Inspired

### 3.1 Data and identity (keys, updates, and memoization)

Match FlatList’s mental model:

- `data: T[]` – source array.
- `renderItem({ item, index })` – pure renderer.
- `keyExtractor(item, index): string` – stable identity.
- `extraData` (optional) – forces row updates when non-item aspects change (mirrors FlatList).

**At the list/wrapper level:**

- Each `SmartCollectionItemWrapper` gets its `key` from `keyExtractor`:
  - `key={keyExtractor(item, index)}` – **just like FlatList**.
  - React uses this key to maintain identity and reuse wrappers when `renderedIndices` or `data` change.
- `SmartCollectionItemWrapper` is memoized (`React.memo`) with a comparator that checks:
  - `index` (number),
  - `itemKey` (output of `keyExtractor`),
  - `estimatedSize` (width/height, usually from `getItemSize` or defaults).
- The wrapper **does not compare `children`**:
  - `renderItem` may return a new React element each render; comparing `children` by reference would break memoization.
  - Instead, we rely on `keyExtractor` and the row’s own memoization for child stability.

**At the row/consumer level:**

- The consumer is responsible for memoizing their row component:
  - Example:
    - `const Row = React.memo(({ item }) => <Card {...} />);`
    - `renderItem={({ item, index }) => <Row item={item} index={index} />}`
- The row can choose its own memo comparator (default shallow props compare is often enough).
- If the row renders **its own internal lists**, the consumer is also responsible for `key` on those children, as in normal React.

**Important clarifications:**

- **Keys are for the wrapper** at the SCV level; we do **not** impose additional keying rules on the consumer’s children.
- SCV’s mount/unmount logic is driven by `renderedIndices` and wrapper keys, not by internal child keys.
- We **do not introduce an `itemVersion` concept** in this design:
  - If an item’s content changes, that should be visible either via:
    - A changed `item` reference / shallow props change, or
    - A change in `extraData` passed to the list, which forces rows to update.
  - There is no extra “version field” the user must maintain.

### 3.2 Range-driven rendering

On each native update:

1. Native emits a **render window** (overscan-like) via your existing event:
   - e.g. `renderWindow = [start, end]` with reason, seqId, velocity, etc.
2. JS computes:
   - `jsStart = max(0, start - jsMargin)`  
   - `jsEnd = min(itemCount - 1, end + jsMargin)`  
   - `nextRendered = [jsStart..jsEnd]` sorted.
3. `setRenderedIndices(prev => nextRendered)` with a simple equality check to avoid no-op updates.

### 3.3 Native range roles in this design

- **visibleRange (native):** purely geometric viewport, not exposed directly to JS for virtualization decisions.
- **rangeToMount / overscanRange (native):** becomes the **`renderWindow`** exposed to JS; this is the only range JS uses (plus `jsMargin`) to compute `renderedIndices`.
- **rangeToRequest / bufferRange (native):**
  - Becomes an **optional, native-only “prefetch window”** that JS does not see.
  - Today, you can treat it as equal to or slightly larger than `rangeToMount`, or even ignore it.
  - In the future it can be used for:
    - **Data prefetch**: drive an `onPrefetch` / `onRequestItems`-style API for indices likely to be needed soon.
    - **Layout warm-up**: if you ever have reliable early size information (e.g., from `getItemSize` or metadata), native can precompute layout for this wider window before indices enter `renderWindow`.

JS virtualization logic is intentionally based only on **`renderWindow` + `jsMargin`**, to keep the JS surface area simple and FlatList-like while still allowing richer native prefetch behavior later.


