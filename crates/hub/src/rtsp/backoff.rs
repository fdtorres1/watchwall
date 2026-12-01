use std::time::Duration;

/// Capped exponential delays for consecutive connection failures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExponentialBackoff {
    initial: Duration,
    max: Duration,
    failures: u32,
}

impl ExponentialBackoff {
    /// Creates a backoff with an initial delay of at least one millisecond.
    pub fn new(initial: Duration, max: Duration) -> Self {
        let initial = initial.max(Duration::from_millis(1));
        Self {
            initial,
            max: max.max(initial),
            failures: 0,
        }
    }

    /// Returns the current delay and records one failure.
    pub fn next_delay(&mut self) -> Duration {
        let max_nanos = self.max.as_nanos();
        let nanos = 1u128
            .checked_shl(self.failures)
            .and_then(|factor| self.initial.as_nanos().checked_mul(factor))
            .unwrap_or(max_nanos)
            .min(max_nanos);
        self.failures = self.failures.saturating_add(1);
        Duration::new(
            (nanos / 1_000_000_000) as u64,
            (nanos % 1_000_000_000) as u32,
        )
    }

    /// Resets the failure count after a successful session.
    pub fn reset(&mut self) {
        self.failures = 0;
    }

    /// Returns the number of consecutive failures.
    pub fn failures(&self) -> u32 {
        self.failures
    }

    /// Reports whether the failure threshold has been reached.
    pub fn is_offline(&self, offline_after_failures: u32) -> bool {
        self.failures >= offline_after_failures.max(1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn doubles_caps_and_resets_delay() {
        let mut backoff = ExponentialBackoff::new(Duration::from_secs(1), Duration::from_secs(5));
        assert!(!backoff.is_offline(0));
        for seconds in [1, 2, 4, 5, 5] {
            assert_eq!(backoff.next_delay(), Duration::from_secs(seconds));
        }
        assert_eq!(backoff.failures(), 5);
        assert!(backoff.is_offline(0));
        assert!(backoff.is_offline(5));
        assert!(!backoff.is_offline(6));
        backoff.reset();
        assert_eq!(backoff.failures(), 0);
        assert_eq!(backoff.next_delay(), Duration::from_secs(1));
    }

    #[test]
    fn clamps_inputs_and_handles_large_failure_counts() {
        let mut clamped = ExponentialBackoff::new(Duration::ZERO, Duration::ZERO);
        assert_eq!(clamped.next_delay(), Duration::from_millis(1));
        assert_eq!(clamped.next_delay(), Duration::from_millis(1));

        let mut backoff = ExponentialBackoff::new(Duration::from_millis(1), Duration::MAX);
        backoff.failures = 64;
        assert_eq!(
            backoff.next_delay(),
            Duration::from_millis(u64::MAX) + Duration::from_millis(1)
        );
        backoff.failures = u32::MAX;
        assert_eq!(backoff.next_delay(), Duration::MAX);
        assert_eq!(backoff.failures(), u32::MAX);
    }
}
