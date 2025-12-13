# Proposal: Override React Native's Subview Management

**Author:** opus4_5  
**Date:** 2025-12-12  
**Status:** Draft  
**Related Issue:** View hierarchy flicker during scroll

---

## Problem Statement

Analysis of hierarchy investigation logs revealed that React Native's default reconciliation is causing flickering by performing "remove-all, add-all" operations on every JS state update.

### Evidence from Logs

1. **Every state update empties the container:**
   ```
   [SCVHierarchy] 📥 ADD to containerView: index=0, containerSubviews=0 (before add)
   ```
   This pattern appears 30+ times, each after a JS state update.

2. **Parent/Container mismatch:**
   ```
   wasInContainerView=NO, currentSuperview=SmartCollectionView
   ```
   Items are being removed from `SmartCollectionView` (React's view), not from `_containerView` (our scroll container).

3. **Full removal on every update:**
   Even a small change like `flipped to active=[8]` causes ALL 18+ items to be removed and re-added.

### Root Cause

React Native's `RCTUIManager` calls `setChildren:` or `manageChildren:` which triggers:
1. `removeReactSubview:` for each existing child
2. `insertReactSubview:atIndex:` for each new child

This creates a brief window where `containerSubviews=0`, causing visible flicker.

---

## Proposed Solution

**Override `insertReactSubview:` and `removeReactSubview:` in `SmartCollectionView.m`** to prevent React from directly managing the view hierarchy. Instead, intercept child registration and manage mounting ourselves.

### Design

```
┌─────────────────────────────────────────────────────────────────────┐
│                     Current Flow (Broken)                           │
├─────────────────────────────────────────────────────────────────────┤
│ React renders → RCTUIManager → removeReactSubview (ALL)             │
│                              → insertReactSubview (ALL)             │
│                              → Brief empty state = FLICKER          │
└─────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────┐
│                     Proposed Flow (Fixed)                           │
├─────────────────────────────────────────────────────────────────────┤
│ React renders → RCTUIManager → insertReactSubview (NO-OP, register) │
│                              → removeReactSubview (NO-OP, unregister)│
│                                                                     │
│ Our Scheduler → mountItemAtIndex (add to _containerView)            │
│               → unmountItemAtIndex (remove from _containerView)     │
│               → No brief empty state = NO FLICKER                   │
└─────────────────────────────────────────────────────────────────────┘
```

### Implementation

#### 1. Override `insertReactSubview:atIndex:`

```objc
- (void)insertReactSubview:(UIView *)subview atIndex:(NSInteger)atIndex
{
    // Don't call super - prevent React from adding to our view hierarchy
    // [super insertReactSubview:subview atIndex:atIndex];
    
    // Register the view for later mounting by our scheduler
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        NSNumber *indexKey = @(item.index);
        
        // Store in registry, don't add to view hierarchy yet
        _childViewRegistry[indexKey] = item;
        
        SCVHierarchyLog(@"📝 Registered item %ld (reactTag=%@) - NOT adding to hierarchy",
                        (long)item.index, item.reactTag);
        
        // Notify scheduler that a new view is available
        [self.scheduler notifyItemRegistered:item.index];
    }
}
```

#### 2. Override `removeReactSubview:`

```objc
- (void)removeReactSubview:(UIView *)subview
{
    // Don't call super - prevent React from removing from our view hierarchy
    // [super removeReactSubview:subview];
    
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        NSNumber *indexKey = @(item.index);
        
        // Only unregister if outside buffer range
        // Items in buffer range should stay registered for quick re-mount
        if (![self isIndexInBufferRange:item.index]) {
            [_childViewRegistry removeObjectForKey:indexKey];
            
            // If currently mounted, unmount
            if ([_mountedIndices containsObject:indexKey]) {
                [self unmountItemAtIndex:item.index];
            }
            
            SCVHierarchyLog(@"📝 Unregistered item %ld (reactTag=%@)",
                            (long)item.index, item.reactTag);
        } else {
            SCVHierarchyLog(@"📝 Keeping item %ld registered (in buffer range)",
                            (long)item.index);
        }
    }
}
```

#### 3. Override `reactSubviews`

```objc
- (NSArray<UIView *> *)reactSubviews
{
    // Return registered views, not actual subviews
    // This keeps React's bookkeeping consistent
    return [_childViewRegistry allValues];
}
```

#### 4. Modify `mountItemAtIndex:` (minimal changes)

```objc
- (void)mountItemAtIndex:(NSInteger)index
{
    NSNumber *indexKey = @(index);
    UIView *item = _childViewRegistry[indexKey];
    
    if (!item) {
        SCVHierarchyLog(@"⚠️ Cannot mount index %ld - not registered", (long)index);
        return;
    }
    
    if ([_mountedIndices containsObject:indexKey]) {
        // Already mounted, just update frame
        [self updateFrameForItemAtIndex:index];
        return;
    }
    
    // Add to container view (our controlled hierarchy)
    [_containerView addSubview:item];
    [_mountedIndices addObject:indexKey];
    
    [self updateFrameForItemAtIndex:index];
    
    SCVHierarchyLog(@"📥 Mounted item %ld to containerView", (long)index);
}
```

---

## Reasoning

### Why This Approach?

1. **Addresses Root Cause:** The flicker happens because React removes all children before adding new ones. By making these operations no-ops, we prevent the "empty container" state entirely.

2. **Minimal Invasiveness:** We only override two methods. The rest of our mounting/unmounting logic stays the same.

3. **Maintains React Compatibility:** By overriding `reactSubviews`, we keep React's internal bookkeeping consistent. React still "thinks" it has the views; we just don't let it manage the actual hierarchy.

4. **Leverages Existing Infrastructure:** We already have `_childViewRegistry`, `_mountedIndices`, and mounting logic. This proposal just changes *when* views enter the registry vs. the actual view hierarchy.

### Why Not Other Approaches?

- **Double buffering:** Too complex, doubles memory usage
- **Alpha/fade transitions:** Treats symptom, not cause
- **More memoization:** Already maximized; React still triggers reconciliation

---

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|------|------------|--------|------------|
| React internal state desync | Medium | High | Override `reactSubviews` to return registered views |
| Event handling breaks | Low | Medium | Views are still in hierarchy, just via `_containerView` |
| Memory leaks | Medium | Medium | Ensure `removeReactSubview` cleans up when outside buffer |
| RCTUIManager assertions | Low | High | Test thoroughly; may need to track `reactTag` separately |

---

## Testing Plan

1. **Verify no flicker:** Visual inspection during scroll
2. **Verify items render:** All indices show correct content
3. **Verify cleanup:** Memory profiling shows no view accumulation
4. **Verify events work:** Touch events on items still fire
5. **Check logs:** Confirm `containerSubviews` never drops to 0 during scroll

---

## Complexity Estimate

- **Implementation:** ~50-100 lines of Objective-C
- **Risk:** Medium (modifying React Native's expected behavior)
- **Reward:** High (directly addresses root cause of flicker)

---

## Conclusion

This proposal directly addresses the identified root cause: React Native's reconciliation empties the view hierarchy on every update. By intercepting `insertReactSubview:` and `removeReactSubview:`, we prevent the "empty container" state that causes flicker while maintaining React's internal consistency.

**Recommendation:** Implement this proposal first as it's the most direct fix with moderate complexity.

