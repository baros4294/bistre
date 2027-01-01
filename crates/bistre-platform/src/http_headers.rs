//! Case-insensitive HTTP header multimap and iterators for `http_types`.

use std::borrow::Cow;

use super::http_types::{HeaderName, HeaderValue, is_valid_static_header_name};

/// Owned header-name key accepted by [`HeaderMap::insert`] and [`HeaderMap::append`].
pub trait IntoHeaderName {
    fn into_header_name(self) -> HeaderName;
}

impl IntoHeaderName for HeaderName {
    fn into_header_name(self) -> HeaderName {
        self
    }
}

impl IntoHeaderName for &'static str {
    fn into_header_name(self) -> HeaderName {
        if is_valid_static_header_name(self) {
            HeaderName::from_borrowed_validated(self)
        } else if let Ok(name) = HeaderName::from_bytes(self.as_bytes()) {
            name
        } else {
            assert!(
                is_valid_static_header_name(self),
                "invalid static header name"
            );
            HeaderName::from_borrowed_validated(self)
        }
    }
}

/// Compact case-insensitive HTTP header multimap backed by a flat `Vec`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeaderMap {
    entries: Vec<(HeaderName, HeaderValue)>,
}

impl HeaderMap {
    pub const fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    pub const fn len(&self) -> usize {
        self.entries.len()
    }

    pub const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Replaces all existing values for `key` with `val`, returning the first replaced value.
    pub fn insert<K: IntoHeaderName>(&mut self, key: K, val: HeaderValue) -> Option<HeaderValue> {
        self.insert_inner(key.into_header_name(), val)
    }

    fn insert_inner(&mut self, name: HeaderName, val: HeaderValue) -> Option<HeaderValue> {
        let prev = self.remove_inner(name.as_str());
        self.entries.push((name, val));
        prev
    }

    /// Appends `val` under `key` without removing existing values; returns `true` if `key` already existed.
    pub fn append<K: IntoHeaderName>(&mut self, key: K, val: HeaderValue) -> bool {
        self.append_inner(key.into_header_name(), val)
    }

    fn append_inner(&mut self, name: HeaderName, val: HeaderValue) -> bool {
        let existed = self.get_inner(name.as_str()).is_some();
        self.entries.push((name, val));
        existed
    }

    /// Removes all entries matching `key` (ASCII case-insensitive), returning the first removed value.
    pub fn remove<K: AsRef<str>>(&mut self, key: K) -> Option<HeaderValue> {
        self.remove_inner(key.as_ref())
    }

    fn remove_inner(&mut self, target: &str) -> Option<HeaderValue> {
        let mut first = None;
        let mut i = 0;
        while i < self.entries.len() {
            if self
                .entries
                .get(i)
                .is_some_and(|(name, _)| name.as_str().eq_ignore_ascii_case(target))
            {
                let (_, val) = self.entries.remove(i);
                if first.is_none() {
                    first = Some(val);
                }
            } else {
                i += 1;
            }
        }
        first
    }

    /// Returns the first value associated with `key` (ASCII case-insensitive).
    pub fn get<K: AsRef<str>>(&self, key: K) -> Option<&HeaderValue> {
        self.get_inner(key.as_ref())
    }

    fn get_inner(&self, target: &str) -> Option<&HeaderValue> {
        self.entries
            .iter()
            .find(|(name, _)| name.as_str().eq_ignore_ascii_case(target))
            .map(|(_, value)| value)
    }

    /// Returns a view over all values associated with `key` (ASCII case-insensitive).
    pub fn get_all<K: AsRef<str>>(&self, key: K) -> GetAll<'_> {
        self.get_all_inner(key.as_ref())
    }

    fn get_all_inner(&self, target: &str) -> GetAll<'_> {
        GetAll {
            entries: &self.entries,
            target: target.to_owned(),
        }
    }

    pub fn contains_key<K: AsRef<str>>(&self, key: K) -> bool {
        self.get_inner(key.as_ref()).is_some()
    }

    pub fn iter(&self) -> Iter<'_> {
        Iter {
            inner: self.entries.iter(),
        }
    }
}

/// View over all values matching a header name in [`HeaderMap::get_all`].
#[derive(Debug)]
pub struct GetAll<'a> {
    entries: &'a [(HeaderName, HeaderValue)],
    target: String,
}

impl<'a> GetAll<'a> {
    pub fn iter(&self) -> GetAllIter<'a, '_> {
        GetAllIter {
            inner: self.entries.iter(),
            target: Cow::Borrowed(&self.target),
        }
    }
}

/// Iterator over matching header values returned by [`GetAll`].
#[derive(Debug)]
pub struct GetAllIter<'a, 'b> {
    inner: std::slice::Iter<'a, (HeaderName, HeaderValue)>,
    target: Cow<'b, str>,
}

impl<'a> Iterator for GetAllIter<'a, '_> {
    type Item = &'a HeaderValue;

    fn next(&mut self) -> Option<Self::Item> {
        for (name, val) in self.inner.by_ref() {
            if name.as_str().eq_ignore_ascii_case(&self.target) {
                return Some(val);
            }
        }
        None
    }
}

impl<'a> IntoIterator for GetAll<'a> {
    type Item = &'a HeaderValue;
    type IntoIter = GetAllIter<'a, 'static>;

    fn into_iter(self) -> Self::IntoIter {
        GetAllIter {
            inner: self.entries.iter(),
            target: Cow::Owned(self.target),
        }
    }
}

impl<'a, 'b> IntoIterator for &'b GetAll<'a> {
    type Item = &'a HeaderValue;
    type IntoIter = GetAllIter<'a, 'b>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

/// Borrowed iterator over `(name, value)` pairs in [`HeaderMap`].
#[derive(Debug)]
pub struct Iter<'a> {
    inner: std::slice::Iter<'a, (HeaderName, HeaderValue)>,
}

impl<'a> Iterator for Iter<'a> {
    type Item = (&'a HeaderName, &'a HeaderValue);

    fn next(&mut self) -> Option<Self::Item> {
        self.inner.next().map(|(k, v)| (k, v))
    }
}

impl IntoIterator for HeaderMap {
    type Item = (HeaderName, HeaderValue);
    type IntoIter = std::vec::IntoIter<(HeaderName, HeaderValue)>;

    fn into_iter(self) -> Self::IntoIter {
        self.entries.into_iter()
    }
}

impl<'a> IntoIterator for &'a HeaderMap {
    type Item = (&'a HeaderName, &'a HeaderValue);
    type IntoIter = Iter<'a>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

impl Extend<(HeaderName, HeaderValue)> for HeaderMap {
    fn extend<T: IntoIterator<Item = (HeaderName, HeaderValue)>>(&mut self, iter: T) {
        for (name, val) in iter {
            self.append(name, val);
        }
    }
}
