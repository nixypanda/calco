use crate::api::{ApiError, Reply};

#[derive(Clone, Debug)]
struct Entry<K, V> {
    key: K,
    value: Option<V>,
    error: Option<ApiError>,
    in_flight: Option<u64>,
    stale: bool,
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
                    value: None,
                    error: None,
                    in_flight: None,
                    stale: true,
                });
                self.entries.len() - 1
            });
        &mut self.entries[index]
    }

    pub fn get(&self, key: &K) -> Option<&V> {
        self.find(key)?.value.as_ref()
    }

    /// A failed refresh keeps showing the value it already had.
    pub fn load(&self, key: &K) -> Load<'_, V> {
        match self.find(key) {
            Some(Entry {
                value: Some(value), ..
            }) => Load::Ready(value),
            Some(Entry {
                error: Some(error), ..
            }) => Load::Failed(error),
            _ => Load::Loading,
        }
    }

    /// Returns a ticket when a request should go out now.
    pub fn begin(&mut self, key: &K) -> Option<u64> {
        self.tickets += 1;
        let ticket = self.tickets;
        let entry = self.entry(key);
        let wanted = entry.stale && entry.in_flight.is_none() && entry.error.is_none();
        wanted.then(|| {
            entry.in_flight = Some(ticket);
            ticket
        })
    }

    pub fn settle(&mut self, key: &K, ticket: u64, reply: Reply<V>) -> bool {
        let entry = self.entry(key);
        if entry.in_flight != Some(ticket) {
            return false;
        }
        entry.in_flight = None;
        match reply {
            Ok(value) => {
                entry.value = Some(value);
                entry.stale = false;
            }
            Err(error) => entry.error = Some(error),
        }
        true
    }

    pub fn put(&mut self, key: &K, value: V) {
        let entry = self.entry(key);
        *entry = Entry {
            key: key.clone(),
            value: Some(value),
            error: None,
            in_flight: None,
            stale: false,
        };
    }

    /// Changes a known value in place. An unknown one is left for its own request to bring.
    pub fn patch(&mut self, key: &K, change: impl FnOnce(&mut V)) {
        let entry = self.entry(key);
        // The response on its way may predate this change.
        entry.stale = entry.stale || entry.in_flight.is_some();
        entry.in_flight = None;
        if let Some(value) = &mut entry.value {
            change(value);
        }
    }

    pub fn invalidate(&mut self, matches: impl Fn(&K) -> bool) {
        for entry in self.entries.iter_mut().filter(|e| matches(&e.key)) {
            entry.stale = true;
            entry.error = None;
            entry.in_flight = None;
        }
    }

    pub fn clear_failed(&mut self) {
        for entry in &mut self.entries {
            entry.error = None;
        }
    }

    pub fn remove(&mut self, key: &K) {
        self.entries.retain(|e| e.key != *key);
    }

    pub fn keys(&self) -> impl Iterator<Item = &K> {
        self.entries.iter().map(|e| &e.key)
    }
}
