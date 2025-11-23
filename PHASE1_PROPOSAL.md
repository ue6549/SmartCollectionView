# 📋 Phase 1 Proposal: Overscan Views + Shadow Buffer Wrappers

## 🎯 What We're Trying to Do

- **Problem today:** Every index added to `renderedIndices` in JS creates a full native view hierarchy and persists in memory. Because `renderedIndices` only grows, memory usage grows unbounded.

- **Goal for Phase 1:**
  1. Mount **full views only for overscan indices**.
  2. Render **wrappers only for shadow buffer indices** (no children).
  3. Keep `renderedIndices` state in JS, but make it **bounded and dynamic** — it should reflect the current overscan + shadow buffer window, not grow forever.
  4. Native scheduler drives lifecycle: it decides which indices are needed, sends them to JS in batches (respecting `maxToRenderPerBatch`), and JS merges/prunes accordingly.

- **Outcome:** Memory stays bounded, scrolling is smooth, and layout metadata is available ahead of time via shadow buffer.

- **Note on Phase 1 Scope:** Phase 1 reduces memory by preventing child view hierarchies for shadow buffer indices. Shadow nodes for wrapper components still exist (React Native creates them for all components in the tree), but this is addressed in Phase 2 with shadow gating. Phase 1 provides significant memory savings by eliminating the expensive child view hierarchies.

---

## 🛠 Components to Add / Change

### 1. **JS Wrapper Component**

Add `SmartCollectionItemWrapper` that respects `activationState`.

- Children are rendered only when `activationState="active"`.
- In shadow buffer, wrapper renders without children.
- Uses native component `SmartCollectionItem` (to be created).

```tsx
// SmartCollectionItemWrapper.tsx

import React from 'react';
import { requireNativeComponent } from 'react-native';

const NativeItem = requireNativeComponent<{
  index: number;
  activationState: 'active' | 'placeholder';
  children?: React.ReactNode;
}>('SmartCollectionItem');

export function SmartCollectionItemWrapper({ 
  index, 
  activationState, 
  children 
}: {
  index: number;
  activationState: 'active' | 'placeholder';
  children?: React.ReactNode;
}) {
  return (
    <NativeItem index={index} activationState={activationState}>
      {activationState === 'active' ? children : null}
    </NativeItem>
  );
}
```

---

### 2. **SmartCollectionView (JS)**

- Keep `renderedIndices` state, but replace/prune based on scheduler updates.
- Maintain `activationStates` map for each index.
- Render wrappers for all indices in `renderedIndices`.
- Ensure `activationStates` stays synchronized with `renderedIndices`.

```tsx
// SmartCollectionView.tsx

interface UpdateIndicesEvent {
  requestedIndices: number[];
  activationMap: Record<number, 'active' | 'placeholder'>;
  bufferRange: [number, number]; // [start, end] inclusive
}

interface SmartCollectionViewNativeProps {
  // ... existing props ...
  onUpdateIndices?: (event: NativeSyntheticEvent<UpdateIndicesEvent>) => void;
  // Keep onRequestItems for backward compatibility during transition
  onRequestItems?: (event: NativeSyntheticEvent<RequestItemsEvent>) => void;
}

export function SmartCollectionView({ 
  data, 
  renderItem, 
  keyExtractor = (_, i) => String(i),
  // ... other existing props ...
}) {
  const [renderedIndices, setRenderedIndices] = useState<number[]>([]);
  const [activationStates, setActivationStates] = useState<Record<number, 'active' | 'placeholder'>>({});

  const handleUpdateIndices = useCallback((event: NativeSyntheticEvent<UpdateIndicesEvent>) => {
    const { requestedIndices, activationMap, bufferRange } = event.nativeEvent;
    const [start, end] = bufferRange;

    // Update renderedIndices: merge new indices, prune outside buffer
    setRenderedIndices(prev => {
      const next = new Set(prev);
      requestedIndices.forEach(i => next.add(i));
      // Prune indices outside bufferRange
      return Array.from(next).filter(i => i >= start && i <= end).sort((a, b) => a - b);
    });

    // Update activationStates: prune outside buffer, merge new states
    setActivationStates(prev => {
      const pruned: Record<number, 'active' | 'placeholder'> = {};
      // Keep only states within buffer range
      Object.keys(prev).forEach(key => {
        const idx = parseInt(key, 10);
        if (idx >= start && idx <= end) {
          pruned[idx] = prev[idx];
        }
      });
      // Merge new activation states
      return { ...pruned, ...activationMap };
    });
  }, []);

  // Initial state: scheduler will emit first update after mount
  // This useEffect ensures we start with empty state (scheduler-driven)
  useEffect(() => {
    setRenderedIndices([]);
    setActivationStates({});
  }, [data.length]); // Reset when data changes

  const itemsToRender = renderedIndices
    .filter(index => index >= 0 && index < data.length)
    .map(index => (
      <SmartCollectionItemWrapper
        key={keyExtractor(data[index], index)}
        index={index}
        activationState={activationStates[index] || 'placeholder'}
      >
        {renderItem({ item: data[index], index })}
      </SmartCollectionItemWrapper>
    ));

  const nativeProps: SmartCollectionViewNativeProps = {
    // ... existing props ...
    onUpdateIndices: handleUpdateIndices,
    // Keep onRequestItems for backward compatibility
    onRequestItems: handleRequestItems, // existing handler
  };

  return (
    <SmartCollectionViewNative {...nativeProps}>
      {itemsToRender}
    </SmartCollectionViewNative>
  );
}
```

---

### 3. **Native Scheduler → JS Contract**

- Scheduler computes ranges (visible, overscan, shadow buffer).
- Emits updates in batches (respecting `maxToRenderPerBatch`).
- Each update includes:
  - `requestedIndices`: batch of indices to add.
  - `activationMap`: index → `"active"` or `"placeholder"`.
  - `bufferRange`: `[start, end]` for pruning.

**Initial State:**
- After mount, scheduler computes initial overscan + shadow buffer range.
- Emits first `onUpdateIndices` with indices in that range.
- All initial indices start as `"active"` (they're in overscan).

```objc
// SmartCollectionViewManager.m

RCT_EXPORT_VIEW_PROPERTY(onUpdateIndices, RCTDirectEventBlock)

// Example payload structure
// self.onUpdateIndices(@{
//   @"requestedIndices": @[@11, @12, @13],
//   @"activationMap": @{ @11: @"placeholder", @12: @"placeholder", @13: @"placeholder" },
//   @"bufferRange": @[@5, @30]  // [start, end] inclusive
// });
```

**Scheduler Pseudocode:**
```objc
- (void)requestItemsIfNeeded {
    NSRange visibleRange = [self visibleRange];
    NSRange overscanRange = [self expandRangeWithOverscan:visibleRange];
    NSRange bufferRange = [self rangeToRequest]; // overscan + shadow buffer
    
    // Find indices that need to be requested
    NSMutableArray<NSNumber *> *needed = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSString *> *activationMap = [NSMutableDictionary dictionary];
    
    for (NSInteger i = bufferRange.location; i < NSMaxRange(bufferRange); i++) {
        if (![self.renderedIndices containsObject:@(i)]) {
            [needed addObject:@(i)];
            
            // Determine activation state
            if (NSLocationInRange(i, overscanRange)) {
                activationMap[@(i)] = @"active";
            } else {
                activationMap[@(i)] = @"placeholder";
            }
        } else {
            // Update activation state for existing indices
            if (NSLocationInRange(i, overscanRange)) {
                activationMap[@(i)] = @"active";
            } else if (NSLocationInRange(i, bufferRange)) {
                activationMap[@(i)] = @"placeholder";
            }
        }
    }
    
    // Batch limit
    if (self.maxToRenderPerBatch > 0 && needed.count > self.maxToRenderPerBatch) {
        needed = [[needed subarrayWithRange:NSMakeRange(0, self.maxToRenderPerBatch)] mutableCopy];
        // Only include activation states for batched indices
        NSMutableDictionary *batchedMap = [NSMutableDictionary dictionary];
        for (NSNumber *idx in needed) {
            if (activationMap[idx]) {
                batchedMap[idx] = activationMap[idx];
            }
        }
        activationMap = batchedMap;
    }
    
    if (needed.count > 0 || activationMap.count > 0) {
        [self.eventBus emitUpdateIndices:needed 
                           activationMap:activationMap 
                              bufferRange:NSMakeRange(bufferRange.location, bufferRange.length)];
    }
}
```

---

### 4. **Native: Registries and Cleanup**

#### Registry Structure Changes

```objc
// SmartCollectionView.h
@property (nonatomic, strong, readonly) NSMutableDictionary<NSNumber *, UIView *> *virtualItems; // Changed from array to dict
@property (nonatomic, strong, readonly) NSMutableDictionary<NSNumber *, SmartCollectionViewWrapperView *> *indexToWrapper; // Already dict
@property (nonatomic, strong, readonly) SmartCollectionViewLayoutCache *layoutCache; // Existing - stores layout specs
@property (nonatomic, strong, readonly) NSMutableDictionary<NSNumber *, UIView *> *childViewRegistry; // reactTag -> UIView
```

**Note:** `layoutCache` already exists and stores `SmartCollectionViewLayoutSpec` objects. We'll use it to persist layout metadata for shadow buffer indices.

#### On Demotion (overscan → buffer) - Option A: Complete Removal

```objc
- (void)demoteItemAtIndex:(NSInteger)index {
    SmartCollectionViewWrapperView *wrapper = _indexToWrapper[@(index)];
    if (!wrapper) return;
    
    // Remove child view from wrapper's hierarchy
    UIView *child = wrapper.subviews.firstObject;
    if (child) {
        [child removeFromSuperview];
        
        // Remove from registries (lose reference - will be recreated by RN when needed)
        [_virtualItems removeObjectForKey:@(index)];
        if (child.reactTag) {
            [_childViewRegistry removeObjectForKey:child.reactTag];
        }
    }
    
    // Persist layout metadata in layoutCache (if not already there)
    // This ensures content size doesn't regress when view is removed
    SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
    if (!spec) {
        // Create spec with estimated size as fallback
        CGSize estimatedSize = [self estimatedSizeForItemAtIndex:index];
        CGRect frame = CGRectMake(0, 0, estimatedSize.width, estimatedSize.height);
        spec = [[SmartCollectionViewLayoutSpec alloc] initWithIndex:index frame:frame];
        [self.layoutCache setSpec:spec forIndex:index];
    }
    // If spec exists, keep it (don't remove on demotion)
    // This ensures content size calculation continues to work
    
    // Wrapper remains mounted in indexToWrapper
    // activationState is handled by JS wrapper component
}
```

**Why this works:**
- `updateContentSize` uses `sizeForItemAtIndex:` which checks `layoutCache` first, then metadata, then estimated size.
- By persisting specs in `layoutCache`, content size calculation continues to work even after child views are removed.
- When item reactivates, React Native recreates the child view, and we update the spec with actual size.

#### On Leaving Buffer

```objc
- (void)removeItemOutsideBuffer:(NSInteger)index {
    // Remove wrapper
    SmartCollectionViewWrapperView *wrapper = _indexToWrapper[@(index)];
    if (wrapper) {
        [wrapper removeFromSuperview];
        [self recycleWrapper:wrapper];
        [_indexToWrapper removeObjectForKey:@(index)];
    }
    
    // Remove child view (if still in registries)
    UIView *child = _virtualItems[@(index)];
    if (child) {
        if (child.reactTag) {
            [_childViewRegistry removeObjectForKey:child.reactTag];
        }
        [_virtualItems removeObjectForKey:@(index)];
    }
    
    // Remove layout metadata (optional - could keep for faster remounting)
    // For now, remove to keep memory bounded
    [self.layoutCache removeSpecForIndex:index];
    
    // Remove from mounted indices
    [_mountedIndices removeObject:@(index)];
}
```

#### On Activation (buffer → overscan)

```objc
- (void)activateItemAtIndex:(NSInteger)index {
    SmartCollectionViewWrapperView *wrapper = _indexToWrapper[@(index)];
    if (!wrapper) return;
    
    // Child view will be created by React Native (JS wrapper renders children)
    // When child view arrives, it will be registered via didAddSubview:
    // At that point, we can update layout cache with actual size
    
    // For now, ensure wrapper is ready
    // The actual child mounting happens through normal React Native reconciliation
}
```

#### Layout and Content Size Handling

The existing implementation already handles this correctly:

- `sizeForItemAtIndex:` checks:
  1. `layoutCache` (persisted specs)
  2. `localData` metadata (from shadow view)
  3. `estimatedItemSize` (fallback)

- `updateContentSize` uses `sizeForItemAtIndex:` for all items, so it automatically:
  - Uses cached specs for demoted items
  - Uses metadata for active items
  - Uses estimated size for items not yet measured

- `performHorizontalLayoutRecompute` updates `layoutCache` with actual sizes when available.

**No changes needed** - the existing logic already ensures content size doesn't regress when views are demoted.

---

## 🔄 States to Handle Differently

- **renderedIndices (JS, bounded):**
  - Still needed in JS.
  - Must be updated incrementally (merge batches).
  - Must be pruned when indices leave buffer.
  - No longer grows unbounded.
  - Synchronized with `activationStates`.

- **activationStates (JS):**
  - Map of index → `"active"` or `"placeholder"`.
  - Drives whether children are rendered inside wrapper.
  - Pruned when indices leave buffer.
  - Updated on every scheduler update (even for existing indices).

- **layoutCache (native):**
  - Per-index size/frame metadata for shadow buffer to compute content size and prevent gaps.
  - Persists while index stays in buffer; evicted when index leaves buffer.
  - Used by `sizeForItemAtIndex:` to ensure content size doesn't regress.

- **virtualItems (native map):**
  - Index → mounted child view (only for overscan).
  - Removed on demotion (Option A) or buffer exit.
  - Changed from array to dictionary for robust insertion/removal.

---

## ✅ Testing Checklist

1. **Slow scroll:** Overscan indices render children; shadow buffer indices render wrappers only.
2. **Fast scroll:** Placeholders occupy frames; no blank gaps.
3. **Scroll back:** Children reappear when `activationState` flips to `"active"`.
4. **Memory profile:** Views outside buffer destroyed; wrappers only in buffer.
5. **Batching:** With small `maxToRenderPerBatch`, indices arrive incrementally; JS merges them correctly.
6. **Pruning:** When buffer window shifts, old indices are removed from `renderedIndices`.
7. **Initial state:** First `onUpdateIndices` includes initial overscan + buffer range.
8. **State sync:** `activationStates` always matches `renderedIndices` (no orphaned states).
9. **Content size:** Content size doesn't regress when items are demoted (uses cached specs).
10. **Edge cases:**
    - Empty `bufferRange`
    - `requestedIndices` outside `bufferRange` (should be filtered)
    - Rapid scroll direction changes
    - `maxToRenderPerBatch = 1` (extreme batching)
    - Data changes (reset behavior)

---

## 📌 Deliverables for Phase 1

- JS `SmartCollectionItemWrapper` component.
- JS `SmartCollectionView` with bounded `renderedIndices` + `activationStates`.
- Native `SmartCollectionItem` component (wrapper view).
- Native scheduler emitting `onUpdateIndices` with batches + `bufferRange`.
- Registry cleanup logic in native (demotion/removal handlers).
- Change `_virtualItems` from array to dictionary.
- Tests verifying bounded memory and correct overscan/buffer behavior.
- Migration guide (if breaking) or backward compatibility layer.

---

## 🔄 Migration Notes

**Backward Compatibility:**
- Keep `onRequestItems` event for existing code.
- `onUpdateIndices` is the new primary event.
- During transition, both events can coexist (scheduler emits both).
- Eventually deprecate `onRequestItems` in favor of `onUpdateIndices`.

**Breaking Changes (if any):**
- If removing `onRequestItems`, document migration path.
- If changing `renderedIndices` behavior, note that it's now bounded.

---

## 📝 Next Steps After Phase 1

Phase 2 will add shadow gating in the custom shadow view to suppress native child creation even if JS accidentally renders children. This will complete the memory optimization by preventing shadow node creation for shadow buffer indices.

---

This Phase 1 provides a FlatList-like interface for consumers, bounded memory, and smooth scrolling. The approach uses Option A (complete removal on demotion) for lower memory usage, and leverages the existing layout/content size calculation logic which already handles estimated vs actual sizes correctly.

