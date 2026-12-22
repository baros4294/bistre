//! Lightweight, zero-cost-in-release deterministic failpoint registry (`cfg(feature = "failpoints")`).
//!
//! When the `failpoints` Cargo feature is disabled (all production/release builds),
//! [`fail_point_bail!`] compiles to an empty block and [`fail_point_hit!`] compiles to `false`,
//! leaving zero runtime branches or symbols.

/// Returns `Err(BistreError)` when failpoint `$name` is armed with [`FailAction::Error`].
/// Compiles to a no-op when `feature = "failpoints"` is disabled.
#[cfg(feature = "failpoints")]
#[macro_export]
macro_rules! fail_point_bail {
    ($name:expr) => {
        $crate::failpoints::check_bail($name)?
    };
}

/// Zero-cost no-op in builds without `feature = "failpoints"`.
#[cfg(not(feature = "failpoints"))]
#[macro_export]
macro_rules! fail_point_bail {
    ($name:expr) => {};
}

/// Evaluates to `true` when failpoint `$name` is armed with [`FailAction::Hit`].
/// Compiles to `false` when `feature = "failpoints"` is disabled.
#[cfg(feature = "failpoints")]
#[macro_export]
macro_rules! fail_point_hit {
    ($name:expr) => {
        $crate::failpoints::check_hit($name)
    };
}

/// Zero-cost `false` in builds without `feature = "failpoints"`.
#[cfg(not(feature = "failpoints"))]
#[macro_export]
macro_rules! fail_point_hit {
    ($name:expr) => {
        false
    };
}

#[cfg(feature = "failpoints")]
mod imp {
    use std::collections::HashMap;
    use std::sync::{LazyLock, Mutex, MutexGuard};
    use std::thread::ThreadId;

    use crate::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};

    /// Action executed when an armed failpoint fires.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum FailAction {
        /// Return an `InternalError` (`failpoint:<name>`).
        Error,
        /// Return `true` from `fail_point_hit!`.
        Hit,
    }

    struct FailRule {
        action: FailAction,
        skip: usize,
        remaining: Option<usize>,
        hits: usize,
        thread_id: Option<ThreadId>,
    }

    static REGISTRY: LazyLock<Mutex<HashMap<String, FailRule>>> = LazyLock::new(Default::default);
    static TEST_LOCK: Mutex<()> = Mutex::new(());

    /// RAII guard that serializes failpoint tests and clears all armed points on drop.
    #[derive(Debug)]
    pub struct FailpointScope {
        _lock: MutexGuard<'static, ()>,
    }

    impl FailpointScope {
        /// Acquires exclusive failpoint control for the current test.
        #[must_use]
        pub fn new() -> Self {
            let lock = lock_or_recover(&TEST_LOCK, "failpoint_lock");
            lock_or_recover(&REGISTRY, "failpoint_registry").clear();
            Self { _lock: lock }
        }

        /// Arms `name` to fire once with `action` after skipping `skip` hits.
        pub fn arm_once(&mut self, name: &str, action: FailAction, skip: usize) {
            self.arm(name, action, skip, Some(1));
        }

        /// Arms `name` to fire once on the current thread only, preventing parallel-test leakage.
        pub fn arm_once_current_thread(&mut self, name: &str, action: FailAction, skip: usize) {
            Self::arm_scoped(
                name,
                action,
                skip,
                Some(1),
                Some(std::thread::current().id()),
            );
        }

        /// Arms `name` to fire `count` times (or forever if `None`) after `skip` hits.
        pub fn arm(&mut self, name: &str, action: FailAction, skip: usize, count: Option<usize>) {
            Self::arm_scoped(name, action, skip, count, None);
        }

        fn arm_scoped(
            name: &str,
            action: FailAction,
            skip: usize,
            count: Option<usize>,
            thread_id: Option<ThreadId>,
        ) {
            lock_or_recover(&REGISTRY, "failpoint_registry").insert(
                name.to_owned(),
                FailRule {
                    action,
                    skip,
                    remaining: count,
                    hits: 0,
                    thread_id,
                },
            );
        }

        /// Returns how many times `name` has fired in this scope.
        #[must_use]
        pub fn hit_count(&self, name: &str) -> usize {
            lock_or_recover(&REGISTRY, "failpoint_registry")
                .get(name)
                .map_or(0, |r| r.hits)
        }
    }

    impl Default for FailpointScope {
        fn default() -> Self {
            Self::new()
        }
    }

    impl Drop for FailpointScope {
        fn drop(&mut self) {
            lock_or_recover(&REGISTRY, "failpoint_registry").clear();
        }
    }

    fn eval(name: &str) -> Option<FailAction> {
        let mut map = lock_or_recover(&REGISTRY, "failpoint_registry");
        let rule = map.get_mut(name)?;
        if let Some(tid) = rule.thread_id
            && tid != std::thread::current().id()
        {
            return None;
        }
        if rule.skip > 0 {
            rule.skip -= 1;
            return None;
        }
        if let Some(rem) = rule.remaining.as_mut() {
            if *rem == 0 {
                return None;
            }
            *rem -= 1;
        }
        rule.hits = rule.hits.saturating_add(1);
        Some(rule.action)
    }

    #[doc(hidden)]
    pub fn check_bail(name: &str) -> BistreResult<()> {
        if matches!(eval(name), Some(FailAction::Error)) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                format!("failpoint:{name}"),
            ));
        }
        Ok(())
    }

    #[doc(hidden)]
    #[must_use]
    pub fn check_hit(name: &str) -> bool {
        matches!(eval(name), Some(FailAction::Hit))
    }
}

#[cfg(feature = "failpoints")]
pub use imp::{FailAction, FailpointScope, check_bail, check_hit};
