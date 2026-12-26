//! Size-minimal sorting helpers that erase the comparator closure via `&mut dyn FnMut`.
//!
//! Standard `slice::sort_by` / `slice::sort_unstable_by` instantiate ~5 KiB of driftsort/ipnsort
//! per `(T, F)` closure pair. Routing non-hot sorts through these `#[inline(never)]` helpers
//! collapses dozens of closure-specialized sorts into one small instantiation per element type.

use core::cmp::Ordering;

#[inline(never)]
fn sift_down<T>(
    slice: &mut [T],
    mut root: usize,
    end: usize,
    cmp: &mut dyn FnMut(&T, &T) -> Ordering,
) {
    loop {
        let left = root.saturating_mul(2).saturating_add(1);
        if left >= end {
            break;
        }
        let right = left.saturating_add(1);
        let mut largest = root;
        if let (Some(a), Some(b)) = (slice.get(largest), slice.get(left))
            && cmp(a, b) == Ordering::Less
        {
            largest = left;
        }
        if right < end
            && let (Some(a), Some(b)) = (slice.get(largest), slice.get(right))
            && cmp(a, b) == Ordering::Less
        {
            largest = right;
        }
        if largest == root {
            break;
        }
        slice.swap(root, largest);
        root = largest;
    }
}

/// Unstable `O(n log n)` in-place heapsort with a dynamically dispatched comparator.
#[inline(never)]
pub fn sort_by_thin<T>(slice: &mut [T], cmp: &mut dyn FnMut(&T, &T) -> Ordering) {
    let len = slice.len();
    if len < 2 {
        return;
    }
    let mut start = len / 2;
    while start > 0 {
        start -= 1;
        sift_down(slice, start, len, cmp);
    }
    let mut end = len;
    while end > 1 {
        end -= 1;
        slice.swap(0, end);
        sift_down(slice, 0, end, cmp);
    }
}

/// Stable `O(n log n)` sort with a dynamically dispatched comparator.
///
/// Uses in-place insertion sort for small slices (`<= 24` elements) and an index-permutation
/// pass backed by the single `sort_by_thin::<usize>` instantiation for larger slices.
#[inline(never)]
pub fn sort_stable_by_thin<T>(slice: &mut [T], cmp: &mut dyn FnMut(&T, &T) -> Ordering) {
    let len = slice.len();
    if len < 2 {
        return;
    }
    if len <= 24 {
        for i in 1..len {
            let mut j = i;
            while j > 0 {
                let should_swap = match (slice.get(j - 1), slice.get(j)) {
                    (Some(prev), Some(curr)) => cmp(prev, curr) == Ordering::Greater,
                    _ => false,
                };
                if !should_swap {
                    break;
                }
                slice.swap(j - 1, j);
                j -= 1;
            }
        }
        return;
    }
    let mut order: Vec<usize> = (0..len).collect();
    sort_by_thin(
        &mut order,
        &mut |&a, &b| match (slice.get(a), slice.get(b)) {
            (Some(va), Some(vb)) => cmp(va, vb).then_with(|| a.cmp(&b)),
            _ => a.cmp(&b),
        },
    );
    apply_permutation(slice, &mut order);
}

#[inline(never)]
fn apply_permutation<T>(slice: &mut [T], order: &mut [usize]) {
    let len = slice.len();
    for i in 0..len {
        let mut curr = i;
        while let Some(&target) = order.get(curr) {
            if target == i {
                if let Some(slot) = order.get_mut(curr) {
                    *slot = curr;
                }
                break;
            }
            if target == curr {
                break;
            }
            slice.swap(curr, target);
            if let Some(slot) = order.get_mut(curr) {
                *slot = curr;
            }
            curr = target;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sort_by_thin_handles_empty_singleton_and_duplicates() {
        let mut empty: Vec<i32> = Vec::new();
        sort_by_thin(&mut empty, &mut Ord::cmp);
        assert_eq!(empty, [] as [i32; 0]);

        let mut single = [42_i32];
        sort_by_thin(&mut single, &mut Ord::cmp);
        assert_eq!(single, [42]);

        let mut vals = [5, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5];
        sort_by_thin(&mut vals, &mut Ord::cmp);
        assert_eq!(vals, [1, 1, 2, 3, 4, 5, 5, 5, 5, 6, 9]);
    }

    #[test]
    fn sort_stable_by_thin_preserves_order_for_small_and_large_slices() {
        let mut small: Vec<(usize, usize)> = (0_usize..16).map(|i| ((15 - i) % 4, i)).collect();
        sort_stable_by_thin(&mut small, &mut |a, b| a.0.cmp(&b.0));
        for pair in small.windows(2) {
            if let [a, b] = pair {
                assert!(a.0 < b.0 || (a.0 == b.0 && a.1 < b.1));
            }
        }

        let mut large: Vec<(usize, usize)> = (0_usize..100).map(|i| ((i * 37) % 7, i)).collect();
        sort_stable_by_thin(&mut large, &mut |a, b| a.0.cmp(&b.0));
        assert_eq!(large.len(), 100);
        for pair in large.windows(2) {
            if let [a, b] = pair {
                assert!(a.0 < b.0 || (a.0 == b.0 && a.1 < b.1));
            }
        }
    }
}
