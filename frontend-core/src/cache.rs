use crate::api::{ApiError, Reply};

#[derive(Clone, Debug)]
struct Entry<K, V> {
    key: K,
    state: State<V>,
}

#[derive(Clone, Debug)]
enum State<V> {
    /// Nothing has been loaded or attempted.
    Empty,
    /// The first request is in flight.
    Loading(u64),
    /// A refresh is in flight; the previous value stays visible.
    Refreshing { value: V, ticket: u64 },
    /// The value is current.
    Ready(V),
    /// The value is older than the server and may be refreshed.
    Stale(V),
    /// A request failed with no previous value to show.
    Failed(ApiError),
    /// A refresh failed, keeping the previous value visible.
    StaleFailed { value: V, error: ApiError },
}

impl<V> State<V> {
    fn value(&self) -> Option<&V> {
        match self {
            Self::Refreshing { value, .. }
            | Self::Ready(value)
            | Self::Stale(value)
            | Self::StaleFailed { value, .. } => Some(value),
            Self::Empty | Self::Loading(_) | Self::Failed(_) => None,
        }
    }
}

/// Values the server owns. A newer request, an invalidation or a local write makes an older
/// response for the same key count for nothing.
#[derive(Clone, Debug)]
pub struct Cache<K, V> {
    entries: Vec<Entry<K, V>>,
    tickets: u64,
}

impl<K, V> Default for Cache<K, V> {
    fn default() -> Self {
        Self {
            entries: Vec::new(),
            tickets: 0,
        }
    }
}

pub enum Load<'a, V> {
    Loading,
    Failed(&'a ApiError),
    Ready(&'a V),
}

impl<'a, V> Load<'a, V> {
    pub fn error(self) -> Option<&'a ApiError> {
        match self {
            Load::Failed(error) => Some(error),
            _ => None,
        }
    }
}

impl<K: Clone + PartialEq, V> Cache<K, V> {
    fn find(&self, key: &K) -> Option<&Entry<K, V>> {
        self.entries.iter().find(|e| e.key == *key)
    }

    fn entry(&mut self, key: &K) -> &mut Entry<K, V> {
        let index = self
            .entries
            .iter()
            .position(|e| e.key == *key)
            .unwrap_or_else(|| {
                self.entries.push(Entry {
                    key: key.clone(),
                    state: State::Empty,
                });
                self.entries.len() - 1
            });
        &mut self.entries[index]
    }

    pub fn get(&self, key: &K) -> Option<&V> {
        self.find(key)?.state.value()
    }

    /// A failed refresh keeps showing the value it already had.
    pub fn load(&self, key: &K) -> Load<'_, V> {
        let Some(entry) = self.find(key) else {
            return Load::Loading;
        };
        match &entry.state {
            State::Ready(value)
            | State::Stale(value)
            | State::Refreshing { value, .. }
            | State::StaleFailed { value, .. } => Load::Ready(value),
            State::Failed(error) => Load::Failed(error),
            State::Empty | State::Loading(_) => Load::Loading,
        }
    }

    /// Returns a ticket when a request should go out now.
    pub fn begin(&mut self, key: &K) -> Option<u64> {
        self.tickets += 1;
        let ticket = self.tickets;
        let entry = self.entry(key);
        let state = std::mem::replace(&mut entry.state, State::Empty);
        let (state, issued) = match state {
            State::Empty => (State::Loading(ticket), Some(ticket)),
            State::Stale(value) => (State::Refreshing { value, ticket }, Some(ticket)),
            other => (other, None),
        };
        entry.state = state;
        issued
    }

    pub fn settle(&mut self, key: &K, ticket: u64, reply: Reply<V>) -> bool {
        let entry = self.entry(key);
        let state = std::mem::replace(&mut entry.state, State::Empty);
        let (state, settled) = match state {
            State::Loading(current) if current == ticket => match reply {
                Ok(value) => (State::Ready(value), true),
                Err(error) => (State::Failed(error), true),
            },
            State::Refreshing {
                value,
                ticket: current,
            } if current == ticket => match reply {
                Ok(value) => (State::Ready(value), true),
                Err(error) => (State::StaleFailed { value, error }, true),
            },
            other => (other, false),
        };
        entry.state = state;
        settled
    }

    pub fn put(&mut self, key: &K, value: V) {
        let entry = self.entry(key);
        entry.state = State::Ready(value);
    }

    /// Changes a known value in place. An unknown one is left for its own request to bring.
    pub fn patch(&mut self, key: &K, change: impl FnOnce(&mut V)) {
        let entry = self.entry(key);
        let state = std::mem::replace(&mut entry.state, State::Empty);
        // The response on its way may predate this change.
        entry.state = match state {
            State::Loading(_) => State::Empty,
            State::Refreshing { mut value, .. } => {
                change(&mut value);
                State::Stale(value)
            }
            State::Ready(mut value) => {
                change(&mut value);
                State::Ready(value)
            }
            State::Stale(mut value) => {
                change(&mut value);
                State::Stale(value)
            }
            State::StaleFailed { mut value, error } => {
                change(&mut value);
                State::StaleFailed { value, error }
            }
            other => other,
        };
    }

    pub fn invalidate(&mut self, matches: impl Fn(&K) -> bool) {
        for entry in self.entries.iter_mut().filter(|e| matches(&e.key)) {
            let state = std::mem::replace(&mut entry.state, State::Empty);
            entry.state = match state {
                State::Refreshing { value, .. }
                | State::Ready(value)
                | State::Stale(value)
                | State::StaleFailed { value, .. } => State::Stale(value),
                State::Empty | State::Loading(_) | State::Failed(_) => State::Empty,
            };
        }
    }

    pub fn clear_failed(&mut self) {
        for entry in &mut self.entries {
            let state = std::mem::replace(&mut entry.state, State::Empty);
            entry.state = match state {
                State::Failed(_) => State::Empty,
                State::StaleFailed { value, .. } => State::Stale(value),
                other => other,
            };
        }
    }

    pub fn remove(&mut self, key: &K) {
        self.entries.retain(|e| e.key != *key);
    }

    pub fn keys(&self) -> impl Iterator<Item = &K> {
        self.entries.iter().map(|e| &e.key)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn error(code: &str) -> ApiError {
        ApiError::Status {
            status: 500,
            code: code.into(),
            message: code.into(),
        }
    }

    #[test]
    fn initial_load_is_loading_and_begin_issues_one_ticket() {
        let mut cache: Cache<i32, i32> = Cache::default();
        assert!(cache.get(&1).is_none());
        assert!(matches!(cache.load(&1), Load::Loading));
        let ticket = cache.begin(&1).expect("first ticket");
        assert!(matches!(cache.load(&1), Load::Loading));
        assert_eq!(cache.begin(&1), None);
        assert_eq!(ticket, 1);
    }

    #[test]
    fn stale_ticket_is_ignored_and_ready_blocks_refresh_until_invalidated() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let first = cache.begin(&1).expect("first ticket");
        cache.invalidate(|key| *key == 1);
        let second = cache.begin(&1).expect("replacement ticket");
        assert_ne!(first, second);
        assert!(!cache.settle(&1, first, Ok(10)));
        assert!(matches!(cache.load(&1), Load::Loading));
        assert!(cache.settle(&1, second, Ok(20)));
        assert_eq!(cache.get(&1), Some(&20));
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 20));
        assert_eq!(cache.begin(&1), None);

        cache.invalidate(|key| *key == 1);
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 20));
        let third = cache.begin(&1).expect("stale value can refresh");
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 20));
        assert!(cache.settle(&1, third, Ok(30)));
        assert_eq!(cache.get(&1), Some(&30));
    }

    #[test]
    fn patch_while_loading_discards_the_old_ticket_and_keeps_the_value_stale() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let first = cache.begin(&1).expect("first ticket");
        assert!(cache.settle(&1, first, Ok(10)));
        cache.invalidate(|_| true);
        let refresh = cache.begin(&1).expect("refresh ticket");
        cache.patch(&1, |value| *value += 5);
        assert_eq!(cache.get(&1), Some(&15));
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 15));
        assert!(!cache.settle(&1, refresh, Ok(99)));
        assert_eq!(cache.get(&1), Some(&15));
        let next = cache.begin(&1).expect("patched value is stale");
        assert!(cache.settle(&1, next, Ok(20)));
        assert_eq!(cache.get(&1), Some(&20));
        assert_eq!(cache.begin(&1), None);

        let mut fresh_cache: Cache<i32, i32> = Cache::default();
        let pending = fresh_cache.begin(&7).expect("first ticket");
        fresh_cache.patch(&7, |_| unreachable!("there is no value yet"));
        assert!(matches!(fresh_cache.load(&7), Load::Loading));
        assert!(!fresh_cache.settle(&7, pending, Ok(1)));
        let retry = fresh_cache.begin(&7).expect("patch returns entry to empty");
        assert!(fresh_cache.settle(&7, retry, Ok(1)));
        assert_eq!(fresh_cache.get(&7), Some(&1));
    }

    #[test]
    fn failed_first_load_is_failed_and_blocks_begin_until_cleared() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let first = cache.begin(&1).expect("first ticket");
        let failure = error("boom");
        assert!(cache.settle(&1, first, Err(failure.clone())));
        assert!(matches!(cache.load(&1), Load::Failed(value) if value == &failure));
        assert!(cache.get(&1).is_none());
        assert_eq!(cache.begin(&1), None);

        cache.clear_failed();
        assert!(matches!(cache.load(&1), Load::Loading));
        let retry = cache.begin(&1).expect("retry after clear");
        assert!(cache.settle(&1, retry, Ok(7)));
        assert_eq!(cache.get(&1), Some(&7));
    }

    #[test]
    fn failed_refresh_keeps_the_value_ready_and_blocks_begin_until_cleared() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let first = cache.begin(&1).expect("first ticket");
        assert!(cache.settle(&1, first, Ok(10)));
        cache.invalidate(|_| true);
        let refresh = cache.begin(&1).expect("refresh ticket");
        let failure = error("offline");
        assert!(cache.settle(&1, refresh, Err(failure.clone())));
        assert_eq!(cache.get(&1), Some(&10));
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 10));
        assert_eq!(cache.begin(&1), None);

        cache.clear_failed();
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 10));
        let retry = cache.begin(&1).expect("retry after clear");
        assert!(cache.settle(&1, retry, Ok(20)));
        assert_eq!(cache.get(&1), Some(&20));
    }

    #[test]
    fn put_replaces_the_state_and_invalidates_any_request_in_flight() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let failure = error("boom");
        let first = cache.begin(&1).expect("first ticket");
        assert!(cache.settle(&1, first, Err(failure)));
        cache.put(&1, 5);
        assert_eq!(cache.get(&1), Some(&5));
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 5));
        assert_eq!(cache.begin(&1), None);

        cache.invalidate(|_| true);
        let refresh = cache.begin(&1).expect("refresh ticket");
        cache.put(&1, 9);
        assert!(!cache.settle(&1, refresh, Ok(100)));
        assert_eq!(cache.get(&1), Some(&9));
        assert_eq!(cache.begin(&1), None);
    }

    #[test]
    fn invalidate_clears_errors_and_preserves_values() {
        let mut cache: Cache<i32, i32> = Cache::default();
        let first = cache.begin(&1).expect("first ticket");
        let failure = error("boom");
        assert!(cache.settle(&1, first, Err(failure)));
        cache.invalidate(|key| *key == 1);
        assert!(matches!(cache.load(&1), Load::Loading));

        let retry = cache.begin(&1).expect("invalidation clears failure");
        assert!(cache.settle(&1, retry, Ok(10)));
        cache.invalidate(|key| *key == 1);
        let refresh = cache.begin(&1).expect("stale value refreshes");
        assert!(cache.settle(&1, refresh, Err(error("offline"))));
        cache.invalidate(|key| *key == 1);
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 10));
        assert!(!cache.settle(&1, refresh, Ok(99)));
        let again = cache
            .begin(&1)
            .expect("failed refresh can retry after invalidation");
        assert!(cache.settle(&1, again, Ok(20)));
        assert_eq!(cache.get(&1), Some(&20));
    }

    #[test]
    fn clear_failed_preserves_fresh_values_and_in_flight_requests() {
        let mut cache: Cache<i32, i32> = Cache::default();
        cache.put(&1, 10);
        cache.clear_failed();
        assert_eq!(cache.begin(&1), None);
        assert!(matches!(cache.load(&1), Load::Ready(value) if *value == 10));

        let loading = cache.begin(&2).expect("loading key");
        let failed_key = cache.begin(&3).expect("failing key");
        assert!(cache.settle(&3, failed_key, Err(error("boom"))));
        cache.clear_failed();
        assert!(cache.settle(&2, loading, Ok(20)));
        assert_eq!(cache.get(&2), Some(&20));
    }

    #[test]
    fn remove_and_keys_track_entries_in_insertion_order() {
        let mut cache: Cache<i32, i32> = Cache::default();
        cache.put(&1, 10);
        cache.put(&2, 20);
        cache.put(&3, 30);
        assert_eq!(cache.keys().copied().collect::<Vec<_>>(), vec![1, 2, 3]);
        cache.remove(&2);
        assert!(cache.get(&2).is_none());
        assert!(matches!(cache.load(&2), Load::Loading));
        assert_eq!(cache.keys().copied().collect::<Vec<_>>(), vec![1, 3]);
        cache.remove(&99);
        assert_eq!(cache.keys().copied().collect::<Vec<_>>(), vec![1, 3]);
    }
}
