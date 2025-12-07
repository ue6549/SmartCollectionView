# Priority 3: JS Render Stabilization - Summary

**Status:** ✅ Complete  
**Date:** December 7, 2025  
**Commit:** `5e366f11`

---

## Key Decisions

### 1. Prop API Redesign
**Problem:** `estimatedItemSize` union type was ambiguous (object vs function).

**Solution:**
- **`defaultItemSize`**: Uniform size for all items (fallback)
- **`getItemSize`**: Per-index sizing function (returns `null` to use default)

**Rationale:** Follows FlatList pattern, clear separation of concerns, enables proper caching.

---

### 2. JS Render Stabilization Strategy

**Approach:**
1. **Stable Keys**: Use `keyExtractor` (required prop) instead of index-based keys
2. **Memoization**: `SmartCollectionItemWrapper` wrapped in `React.memo` with stable props
3. **Prop Stability**: 
   - Module-level constants (`FLAT_LIST_DEFAULT_SIZE`)
   - Per-index caching for `getItemSize` results
4. **State Guarding**: Return previous reference if state content is unchanged
5. **No Manual Caching**: Removed `childrenCacheRef` - rely on React reconciliation

**Consumer Pattern:**
```tsx
const Row = React.memo(({ item, index }) => <YourRowComponent item={item} />);
const renderItem = useCallback(({ item, index }) => <Row item={item} index={index} />, []);
```

---

## Implementation Details

### Bug Fixes
- **State Mutation**: Fixed `prev.sort()` → `[...prev].sort()` 
- **Cache Invalidation**: Changed `[data.length]` → `[data]` dependency

### Caching Strategy
- `getItemSize` results cached per-index (stable references for `React.memo`)
- `defaultItemSize` used directly (stable from props or module constant)
- Cache cleared on `data` or `getItemSize` prop changes

---

## Verification Results

**Log Analysis (`js-stab-logs-1.txt`):**
- ✅ **Zero JS renders during stable scrolling** (lines 5000-11000)
- ✅ **Only 31 total renders** in entire session (mostly initial + state changes)
- ✅ **Renders only on meaningful state changes** (overscan enter/exit)
- ✅ **Native scheduler correctly suppresses emissions** when `overscanRange` unchanged

**Conclusion:** Unnecessary JS renders eliminated. Scrolling decoupled from JS thread.

---

## Known Limitations

### Remaining Flicker
**Status:** Visual flicker persists in simulator.

**Root Cause:** Native view lifecycle (mounting/unmounting), not JS rendering.

**Evidence:**
- JS state is stable during flicker periods
- No rapid frame updates detected
- No content size thrashing

**Next Steps:** Address in separate native optimization task (Priority 4/5).

---

## Files Changed

- `SmartCollectionView.tsx` - Prop redesign, caching, stabilization
- `SmartCollectionItemWrapper.tsx` - Prop rename, memoization
- `HorizontalListWidget.tsx` - Consumer update
- Native components - Updated to use `defaultItemSize`

---

## Acceptance Criteria (Met)

- [x] `keyExtractor` in place and used for keys
- [x] `SmartCollectionItemWrapper` memoized; props stable
- [x] No manual element registry; `childrenCacheRef` removed
- [x] Instrumentation shows no unnecessary remounts
- [x] Re-render cost bounded to activation edge changes

---

## References

- Original Plan: `gpt5_1-final plan for js render stabilisation.md` (archived)
- Implementation: Commit `5e366f11`
- Verification: `opus4_5_priority3_review_4.md` (archived)

