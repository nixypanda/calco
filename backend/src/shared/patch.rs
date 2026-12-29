use serde::{Deserialize, Deserializer};

/// With `#[serde(default)]`, tells an explicit `null` from an omitted field, which
/// serde reads alike: `Option<Option<T>>` becomes `Some(None)` for `null`.
pub fn deserialize_present<'de, T, D>(deserializer: D) -> Result<Option<T>, D::Error>
where
    T: Deserialize<'de>,
    D: Deserializer<'de>,
{
    T::deserialize(deserializer).map(Some)
}
