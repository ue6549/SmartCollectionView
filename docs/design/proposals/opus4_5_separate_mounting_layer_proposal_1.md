# Proposal: Separate Mounting Layer Architecture

**Author:** opus4_5  
**Date:** 2025-12-12  
**Status:** Draft  
**Related Issue:** View hierarchy flicker during scroll

---

## Problem Statement

React Native's reconciliation causes flicker by performing "remove-all, add-all" operations. The hierarchy investigation logs show:

- `containerSubviews=0` appears after every JS state update
- All items are removed from `SmartCollectionView` then re-added
- The brief empty state causes visible flicker

The core issue: **React manages children of `SmartCollectionView`, but we want children in `_containerView`**. This creates a parent/container mismatch.

---

## Proposed Solution

**Create a separate mounting layer** where `SmartCollectionItem` views are never React's direct children. Instead:

1. React renders `SmartCollectionItem` components that create native views
2. Those views are immediately "adopted" into a separate mounting container
3. Our scheduler positions them in `_containerView`
4. React's reconciliation affects its tracking, not the actual view hierarchy

### Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                     Current Architecture                            │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  SmartCollectionView (UIScrollView)                                 │
│  ├── _containerView (UIView)                                        │
│  │   └── (Items should be here, but React puts them in parent)      │
│  └── SmartCollectionItem[0..N] ← React adds here, causes flicker    │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────┐
│                     Proposed Architecture                           │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  SmartCollectionView (UIScrollView)                                 │
│  ├── _containerView (UIView)                                        │
│  │   └── SmartCollectionItem[0..N] ← We manage these directly       │
│  │                                                                  │
│  └── _reactChildrenHolder (hidden, zero-size)                       │
│      └── (React thinks children are here, but it's invisible)       │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

### Key Insight

React Native's `RCTUIManager` calls `insertReactSubview:atIndex:` which by default adds to `self.subviews`. If we redirect these to a hidden holder view, React's "remove-all, add-all" affects only the hidden holder, not the visible `_containerView`.

---

## Implementation

### 1. Add Hidden Holder View

In `commonInit`:

```objc
- (void)commonInit
{
    // ... existing initialization ...
    
    // Create hidden holder for React's child management
    _reactChildrenHolder = [[UIView alloc] initWithFrame:CGRectZero];
    _reactChildrenHolder.hidden = YES;
    _reactChildrenHolder.userInteractionEnabled = NO;
    [self addSubview:_reactChildrenHolder];
    
    // Container for actually visible items
    _containerView = [[UIView alloc] initWithFrame:self.bounds];
    _containerView.clipsToBounds = NO;
    [self addSubview:_containerView];
}
```

### 2. Override `insertReactSubview:atIndex:`

```objc
- (void)insertReactSubview:(UIView *)subview atIndex:(NSInteger)atIndex
{
    // Let React add to the hidden holder (satisfies RCTUIManager)
    [_reactChildrenHolder insertSubview:subview atIndex:atIndex];
    
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        NSNumber *indexKey = @(item.index);
        
        // Register for our mounting system
        _childViewRegistry[indexKey] = item;
        
        SCVHierarchyLog(@"📝 Registered item %ld in holder, awaiting mount",
                        (long)item.index);
        
        // Notify scheduler
        [self.scheduler notifyItemRegistered:item.index];
    }
}
```

### 3. Override `removeReactSubview:`

```objc
- (void)removeReactSubview:(UIView *)subview
{
    // Let React remove from holder (satisfies RCTUIManager)
    [subview removeFromSuperview]; // removes from _reactChildrenHolder
    
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        NSNumber *indexKey = @(item.index);
        
        // Unmount from container if mounted
        if ([_mountedIndices containsObject:indexKey]) {
            [self unmountItemAtIndex:item.index];
        }
        
        // Unregister
        [_childViewRegistry removeObjectForKey:indexKey];
        
        SCVHierarchyLog(@"📝 Unregistered item %ld", (long)item.index);
    }
}
```

### 4. Override `reactSubviews`

```objc
- (NSArray<UIView *> *)reactSubviews
{
    // Return holder's subviews to keep React consistent
    return _reactChildrenHolder.subviews;
}
```

### 5. Modify `mountItemAtIndex:`

```objc
- (void)mountItemAtIndex:(NSInteger)index
{
    NSNumber *indexKey = @(index);
    SmartCollectionItem *item = _childViewRegistry[indexKey];
    
    if (!item) {
        SCVHierarchyLog(@"⚠️ Cannot mount index %ld - not registered", (long)index);
        return;
    }
    
    if ([_mountedIndices containsObject:indexKey]) {
        // Already in _containerView, just update frame
        [self updateFrameForItemAtIndex:index];
        return;
    }
    
    // Move from holder to container
    // Note: removeFromSuperview is implicit when adding to new parent
    [_containerView addSubview:item];
    [_mountedIndices addObject:indexKey];
    
    [self updateFrameForItemAtIndex:index];
    
    SCVHierarchyLog(@"📥 Mounted item %ld (moved from holder to container)", (long)index);
}
```

### 6. Modify `unmountItemAtIndex:`

```objc
- (void)unmountItemAtIndex:(NSInteger)index
{
    NSNumber *indexKey = @(index);
    SmartCollectionItem *item = _childViewRegistry[indexKey];
    
    if (!item || ![_mountedIndices containsObject:indexKey]) {
        return;
    }
    
    // Move back to holder (keeps React happy, item still exists)
    [_reactChildrenHolder addSubview:item];
    [_mountedIndices removeObject:indexKey];
    
    SCVHierarchyLog(@"📤 Unmounted item %ld (moved to holder)", (long)index);
}
```

---

## Reasoning

### Why This Approach?

1. **Clean Separation:** React manages its holder; we manage `_containerView`. No interference.

2. **React Stays Happy:** `insertReactSubview:` and `removeReactSubview:` actually do add/remove from a view. This satisfies any assertions in `RCTUIManager`.

3. **No Empty Container State:** When React does its "remove-all, add-all", it happens in the hidden `_reactChildrenHolder`. The visible `_containerView` is unaffected.

4. **Views Persist:** Items moved to `_containerView` stay there until WE unmount them. React's reconciliation can't touch them.

5. **Easy Cleanup:** When React calls `removeReactSubview:`, we unmount from container AND remove from registry. Clean lifecycle.

### Comparison to Proposal 1 (Override-Only)

| Aspect | Proposal 1 (No-Op Override) | Proposal 2 (Separate Layer) |
|--------|----------------------------|----------------------------|
| React compatibility | Medium (no-ops may confuse) | High (actual add/remove) |
| Complexity | Lower | Slightly higher |
| Memory overhead | None | One extra hidden view |
| Risk of RCTUIManager issues | Higher | Lower |
| Debugging visibility | Views "disappear" from React's perspective | Views move between containers |

### Why Not Other Approaches?

- **No-op overrides alone (Proposal 1):** Risk of RCTUIManager assertions if it expects views to actually be added.
- **Double buffering:** Doubles memory, complex synchronization.
- **More memoization:** React still triggers reconciliation.

---

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|------|------------|--------|------------|
| Hit testing issues | Medium | Medium | Ensure `_containerView` is in front of `_reactChildrenHolder` |
| View lifecycle confusion | Low | Low | Clear logging of moves between holder and container |
| Memory if holder accumulates | Low | Medium | Monitor holder.subviews.count; should match registered items |
| React internal checks | Low | Medium | Holder is real view with real subviews; should pass checks |

---

## Testing Plan

1. **Verify no flicker:** Visual inspection during scroll
2. **Verify mounting works:** Items appear when scrolled into view
3. **Verify unmounting works:** Items removed from container when scrolled out
4. **Check holder state:** `_reactChildrenHolder.subviews.count` equals registered items
5. **Memory profiling:** No view accumulation
6. **Event handling:** Touch events work on mounted items
7. **Verify logs:** `containerSubviews` for `_containerView` is stable during scroll

---

## Complexity Estimate

- **Implementation:** ~80-120 lines of Objective-C
- **Risk:** Low-Medium (cleaner React integration)
- **Reward:** High (directly addresses root cause)

---

## Conclusion

This proposal creates a clean separation between React's view management and our scroll container. By redirecting React's child operations to a hidden holder view, we prevent its "remove-all, add-all" reconciliation from affecting the visible `_containerView`.

**Recommendation:** This approach is slightly more complex than Proposal 1 but has better React compatibility and lower risk of RCTUIManager issues. Consider this if Proposal 1 encounters React-side problems.

---

## Appendix: Flow Comparison

### Before (Current - Causes Flicker)

```
JS State Update
    ↓
React reconciles → calls removeReactSubview × N
    ↓
SmartCollectionView.subviews becomes empty (FLICKER!)
    ↓
React reconciles → calls insertReactSubview × N
    ↓
SmartCollectionView.subviews populated again
```

### After (Proposed - No Flicker)

```
JS State Update
    ↓
React reconciles → calls removeReactSubview × N
    ↓
_reactChildrenHolder.subviews changes (hidden, invisible)
_containerView.subviews unchanged (NO FLICKER)
    ↓
React reconciles → calls insertReactSubview × N
    ↓
Items registered, scheduler notified
    ↓
Scheduler decides what to mount → mountItemAtIndex
    ↓
Items move to _containerView (controlled, no gaps)
```

