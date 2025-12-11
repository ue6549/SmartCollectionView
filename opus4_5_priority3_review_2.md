# Code Review: Priority 3 Implementation – JS Render Stabilization

**Model:** Claude Opus 4.5  
**Feature:** Priority 3 (JS Render Stabilization)  
**Review #:** 2  
**Date:** December 7, 2025  
**Updated:** Final design clarified by user

---

## Summary

This implementation addresses the issues identified in `gpt5_1_priority3_implementation_2.md`. The changes focus on stabilizing React element references to prevent unnecessary re-renders.

---

## ✅ Design Decisions (Clarified by User)

| Question | Answer |
|----------|--------|
| Object-based `estimatedItemSize` intended? | **No** - was not intended |
| Add separate `defaultItemSize` prop? | **Yes** |
| Follow FlatList's function-only pattern? | **Yes** |

---

## 🏗️ Final Prop Design

### Current (Wrong)

```typescript
estimatedItemSize?: {width: number, height: number} | ((item: any, index: number) => {width: number, height: number});
```

### Proposed (Correct)

```typescript
interface SmartCollectionViewProps {
  /**
   * Default size for all items.
   * Used as fallback when getItemSize is not provided or returns null.
   * This is the uniform size applied to every item by default.
   */
  defaultItemSize?: {width: number, height: number};
  
  /**
   * Per-index sizing function (follows FlatList's getItemLayout pattern).
   * Called for each item to get its estimated size.
   * Return null to use defaultItemSize for that item.
   * 
   * @param item - The data item at this index
   * @param index - The index of the item
   * @returns Size object or null to use default
   */
  getItemSize?: (item: any, index: number) => {width: number, height: number} | null;
}
```

### Semantics

| Prop | Purpose | Caching Strategy |
|------|---------|------------------|
| `defaultItemSize` | Uniform fallback size for all items | Cache once (single value) |
| `getItemSize` | Per-index sizing (like FlatList's `getItemLayout`) | Cache per-index |

### Resolution Logic

```typescript
const getEstimatedItemSize = (index: number): {width: number, height: number} => {
  // 1. Try per-index sizing first
  if (getItemSize && index >= 0 && index < data.length) {
    const perIndexSize = getItemSize(data[index], index);
    if (perIndexSize) {
      // Cache per-index result
      return perIndexSize;
    }
  }
  
  // 2. Fall back to defaultItemSize
  if (defaultItemSize) {
    return defaultItemSize; // Already stable from props (or cached once)
  }
  
  // 3. Internal fallback
  return INTERNAL_DEFAULT_SIZE;
};
```

### Consumer Examples

**Uniform sizing (all items same size):**
```tsx
<SmartCollectionView
  data={items}
  keyExtractor={(item) => item.id}
  renderItem={renderItem}
  defaultItemSize={{width: 100, height: 80}}  // ✅ Same for all
/>
```

**Per-index sizing (varies by item):**
```tsx
<SmartCollectionView
  data={items}
  keyExtractor={(item) => item.id}
  renderItem={renderItem}
  defaultItemSize={{width: 100, height: 80}}  // Fallback
  getItemSize={(item, index) => ({           // ✅ Per-index
    width: item.width,
    height: item.height
  })}
/>
```

**Per-index with fallback for some items:**
```tsx
<SmartCollectionView
  data={items}
  keyExtractor={(item) => item.id}
  renderItem={renderItem}
  defaultItemSize={{width: 100, height: 80}}
  getItemSize={(item, index) => {
    // Return null for items without known size
    if (!item.width || !item.height) return null;  // Uses defaultItemSize
    return {width: item.width, height: item.height};
  }}
/>
```

---

## 🐛 BUGS TO FIX

### BUG 1: Remove Object Option from `estimatedItemSize` (BREAKING CHANGE)

**Current:**
```typescript
estimatedItemSize?: {width: number, height: number} | ((item: any, index: number) => {width: number, height: number});
```

**Fix:** Replace with two separate props:
```typescript
defaultItemSize?: {width: number, height: number};
getItemSize?: (item: any, index: number) => {width: number, height: number} | null;
```

---

### BUG 2: Cache Only Clears on `data.length` Change (CRITICAL)

**Location:** Lines 198-206

**Current:**
```typescript
useEffect(() => {
  setRenderedIndices([]);
  setActivationStates({});
  estimatedSizeCacheRef.current.clear();
  // ...
}, [data.length]);  // ❌ Only triggers on length change
```

**Fix:**
```typescript
}, [data]); // ✅ Triggers on any data change
```

---

### BUG 3: Caching Logic Needs Update

**Current caching in `getEstimatedItemSize`:**
```typescript
if (estimatedSizeCacheRef.current.has(index)) {
  return estimatedSizeCacheRef.current.get(index)!;
}
// ... logic for object vs function ...
```

**New caching logic:**
```typescript
const getEstimatedItemSize = useCallback((index: number): {width: number, height: number} => {
  // Check per-index cache first
  if (estimatedSizeCacheRef.current.has(index)) {
    return estimatedSizeCacheRef.current.get(index)!;
  }
  
  let result: {width: number, height: number};
  
  // Try per-index sizing
  if (getItemSize && index >= 0 && index < data.length) {
    const perIndexSize = getItemSize(data[index], index);
    if (perIndexSize) {
      result = perIndexSize;
      // Cache per-index result
      estimatedSizeCacheRef.current.set(index, result);
      return result;
    }
  }
  
  // Fall back to defaultItemSize (stable from props) or internal default
  return defaultItemSize ?? FLAT_LIST_DEFAULT_SIZE;
}, [getItemSize, defaultItemSize, data]);
```

**Note:** `defaultItemSize` doesn't need caching - it's either:
- A stable prop reference (consumer's responsibility to memoize if inline)
- Or `FLAT_LIST_DEFAULT_SIZE` which is module-level constant

---

## ✅ Changes Already Correct

1. **`FLAT_LIST_DEFAULT_SIZE` at module scope** - Stable reference ✅
2. **`prev.sort()` mutation fixed** - Uses spread operator ✅
3. **JSDoc documentation** - Needs update for new props
4. **`keyExtractor` integration** - Follows FlatList pattern ✅
5. **Removed `childrenCacheRef`** - Simplified correctly ✅
6. **Added `onUpdateIndices` to native props** - Type safety ✅

---

## 📋 Implementation Checklist

### Props Changes

- [ ] Remove `estimatedItemSize` prop
- [ ] Add `defaultItemSize?: {width: number, height: number}`
- [ ] Add `getItemSize?: (item: any, index: number) => {width: number, height: number} | null`
- [ ] Update `SmartCollectionViewNativeProps` for native component
- [ ] Update default value handling

### Caching Changes

- [ ] Update `getEstimatedItemSize` to use new props
- [ ] Per-index caching only for `getItemSize` results
- [ ] No caching needed for `defaultItemSize` (stable prop or constant)
- [ ] Change `[data.length]` to `[data]` in useEffect

### Documentation

- [ ] Update JSDoc for `defaultItemSize`
- [ ] Update JSDoc for `getItemSize`
- [ ] Update consumer examples in `HorizontalListWidget.tsx`

### Native Side

- [ ] Update `SmartCollectionViewManager.m` to handle `defaultItemSize`
- [ ] Remove object-based `estimatedItemSize` handling if present

---

## Acceptance Criteria (Updated)

- [x] No state mutation (`prev.sort` fixed)
- [x] Stable defaults (`FLAT_LIST_DEFAULT_SIZE` at module scope)
- [ ] New prop design: `defaultItemSize` + `getItemSize`
- [ ] Per-index caching for `getItemSize` results only
- [ ] Cache clears when `data` reference changes (not just length)
- [ ] JSDoc updated for new props
- [ ] No breaking changes to API behavior (just prop names)
- [x] All linter errors resolved

---

## Migration Guide (For Consumers)

### Before
```tsx
// Object-based (uniform)
<SmartCollectionView
  estimatedItemSize={{width: 100, height: 80}}
/>

// Function-based (per-index)
<SmartCollectionView
  estimatedItemSize={(item, index) => ({width: item.width, height: item.height})}
/>
```

### After
```tsx
// Uniform sizing
<SmartCollectionView
  defaultItemSize={{width: 100, height: 80}}
/>

// Per-index sizing
<SmartCollectionView
  defaultItemSize={{width: 100, height: 80}}  // Fallback
  getItemSize={(item, index) => ({width: item.width, height: item.height})}
/>

// Per-index with selective fallback
<SmartCollectionView
  defaultItemSize={{width: 100, height: 80}}
  getItemSize={(item, index) => item.hasSize ? {width: item.width, height: item.height} : null}
/>
```

---

## Files to Change

- `SmartCollectionViewPOC/src/components/SmartCollectionView.tsx` - Main component
- `SmartCollectionViewPOC/src/components/HorizontalListWidget.tsx` - Consumer example
- `SmartCollectionViewPOC/ios/SmartCollectionView/SmartCollectionView/SmartCollectionViewManager.m` - Native props

## Related Documents

- `gpt5_1_priority3_implementation_2.md` (original plan - needs update)
- `opus4_5_priority3_implementation_1.md` (previous review)
- `gemini3_priority3_implementation_1.md` (previous review)
