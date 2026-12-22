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
    use std::sync::{Mutex, MutexGuard, OnceLock};

    use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};

    /// Action executed when an armed failpoint fires.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum FailAction {
        /// Return an `InternalError` (`failpoint:<name>`).
        Error,
        /// Return `true` from `fail_point_hit!`.
        Hit,
    }

    #[derive(Debug, Clone)]
    struct FailRule {
        action: FailAction,
        skip: usize,
        remaining: Option<usize>,
        hits: usize,
    }

    static REGISTRY: OnceLock<Mutex<HashMap<String, FailRule>>> = OnceLock::new();
    static TEST_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

    fn registry() -> &'static Mutex<HashMap<String, FailRule>> {
        REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
    }

    /// RAII guard that serializes failpoint tests and clears all armed points on drop.
    #[derive(Debug)]
    pub struct FailpointScope {
        _lock: MutexGuard<'static, ()>,
        armed: Vec<String>,
    }

    impl FailpointScope {
        /// Acquires exclusive failpoint control for the current test.
        #[must_use]
        pub fn new() -> Self {
            let lock = lock_or_recover(TEST_LOCK.get_or_init(|| Mutex::new(())), "failpoint_lock");
            lock_or_recover(registry(), "failpoint_registry").clear();
            Self {
                _lock: lock,
                armed: Vec::new(),
            }
        }

        /// Arms `name` to fire once with `action` after skipping `skip` hits.
        pub fn arm_once(&mut self, name: &str, action: FailAction, skip: usize) {
            self.arm(name, action, skip, Some(1));
        }

        /// Arms `name` to fire `count` times (or forever if `None`) after `skip` hits.
        pub fn arm(&mut self, name: &str, action: FailAction, skip: usize, count: Option<usize>) {
            let mut map = lock_or_recover(registry(), "failpoint_registry");
            map.insert(
                name.to_owned(),
                FailRule {
                    action,
                    skip,
                    remaining: count,
                    hits: 0,
                },
            );
            if !self.armed.iter().any(|n| n == name) {
                self.armed.push(name.to_owned());
            }
        }

        /// Disarms a specific failpoint immediately.
        pub fn disarm(&mut self, name: &str) {
            lock_or_recover(registry(), "failpoint_registry").remove(name);
            self.armed.retain(|n| n != name);
        }

        /// Returns how many times `name` has fired in this scope.
        #[must_use]
        pub fn hit_count(&self, name: &str) -> usize {
            lock_or_recover(registry(), "failpoint_registry")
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
            let mut map = lock_or_recover(registry(), "failpoint_registry");
            for name in &self.armed {
                map.remove(name);
            }
        }
    }

    fn eval(name: &str) -> Option<FailAction> {
        let mut map = lock_or_recover(registry(), "failpoint_registry");
        let rule = map.get_mut(name)?;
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
