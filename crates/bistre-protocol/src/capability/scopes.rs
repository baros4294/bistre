//! Network host and tool scope sets bound to capability tokens.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

/// Network egress host scope bound to a capability token.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "hosts")]
pub enum NetworkHostScope {
    #[default]
    DenyAll,
    AllowList(BTreeSet<String>),
    AnyPublic,
}

impl<'de> Deserialize<'de> for NetworkHostScope {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ScopeVisitor;
        impl<'de> serde::de::Visitor<'de> for ScopeVisitor {
            type Value = NetworkHostScope;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a NetworkHostScope object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut kind: Option<String> = None;
                let mut hosts: Option<BTreeSet<String>> = None;
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "kind" => kind = Some(map.next_value()?),
                        "hosts" => hosts = Some(map.next_value()?),
                        _ => {
                            let _ignored: serde::de::IgnoredAny = map.next_value()?;
                        }
                    }
                }
                match kind.as_deref() {
                    Some("deny_all") => Ok(NetworkHostScope::DenyAll),
                    Some("any_public") => Ok(NetworkHostScope::AnyPublic),
                    Some("allow_list") => Ok(NetworkHostScope::AllowList(
                        hosts.ok_or_else(|| serde::de::Error::missing_field("hosts"))?,
                    )),
                    Some(other) => Err(serde::de::Error::unknown_variant(
                        other,
                        &["deny_all", "allow_list", "any_public"],
                    )),
                    None => Err(serde::de::Error::missing_field("kind")),
                }
            }
        }
        deserializer.deserialize_map(ScopeVisitor)
    }
}

impl NetworkHostScope {
    /// Normalizes a hostname to lowercase ASCII without trailing dots or path/port delimiters.
    pub fn normalize_host(raw: &str) -> Option<String> {
        let trimmed = raw.trim().trim_end_matches('.').to_ascii_lowercase();
        let valid = !trimmed.is_empty()
            && !trimmed.contains(['/', '\\', ':', '?', '#', '@'])
            && !trimmed.chars().any(|c| c.is_whitespace() || c.is_control());
        valid.then_some(trimmed)
    }

    /// Extracts and normalizes the hostname from an `http://` or `https://` URL.
    pub fn extract_url_host(raw_url: &str) -> Option<String> {
        let trimmed = raw_url.trim();
        let after_scheme = trimmed
            .strip_prefix("https://")
            .or_else(|| trimmed.strip_prefix("http://"))
            .or_else(|| {
                let (scheme, rest) = trimmed.split_once("://")?;
                let lower = scheme.to_ascii_lowercase();
                (lower == "https" || lower == "http").then_some(rest)
            })?;
        let authority = after_scheme.split(['/', '?', '#']).next()?;
        let host_port = authority.rsplit_once('@').map_or(authority, |(_, hp)| hp);
        let host = if let Some(rest) = host_port.strip_prefix('[') {
            rest.split(']').next()?
        } else {
            host_port.split(':').next()?
        };
        Self::normalize_host(host)
    }

    /// Builds a normalized allowlist scope from raw host strings.
    pub fn allow_hosts(hosts: impl IntoIterator<Item = impl AsRef<str>>) -> Self {
        let set: BTreeSet<String> = hosts
            .into_iter()
            .filter_map(|h| Self::normalize_host(h.as_ref()))
            .collect();
        if set.is_empty() {
            Self::DenyAll
        } else {
            Self::AllowList(set)
        }
    }

    /// Returns `true` when `host` is permitted by this scope.
    pub fn allows_host(&self, host: &str) -> bool {
        let Some(norm) = Self::normalize_host(host) else {
            return false;
        };
        match self {
            Self::DenyAll => false,
            Self::AllowList(allowed) => allowed.contains(&norm),
            Self::AnyPublic => true,
        }
    }

    /// Returns `true` when `self` is strictly no wider than `parent`.
    pub fn is_subset_of(&self, parent: &Self) -> bool {
        match (self, parent) {
            (Self::DenyAll, _) | (Self::AnyPublic | Self::AllowList(_), Self::AnyPublic) => true,
            (Self::AllowList(child), Self::AllowList(par)) => child
                .iter()
                .all(|h| Self::normalize_host(h).is_some_and(|n| par.contains(&n))),
            (Self::AllowList(_) | Self::AnyPublic, Self::DenyAll)
            | (Self::AnyPublic, Self::AllowList(_)) => false,
        }
    }

    /// Returns the strict intersection of `self` and `other` (never wider than either).
    #[must_use]
    pub fn intersect(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::DenyAll, _) | (_, Self::DenyAll) => Self::DenyAll,
            (Self::AnyPublic, scope) | (scope, Self::AnyPublic) => scope.clone().normalized(),
            (Self::AllowList(a), Self::AllowList(b)) => {
                let norm_b: BTreeSet<String> =
                    b.iter().filter_map(|h| Self::normalize_host(h)).collect();
                let inter = a
                    .iter()
                    .filter_map(|h| Self::normalize_host(h))
                    .filter(|h| norm_b.contains(h));
                Self::allow_hosts(inter)
            }
        }
    }

    pub(super) fn normalized(self) -> Self {
        match self {
            Self::AllowList(hosts) => Self::allow_hosts(hosts),
            other => other,
        }
    }
}

/// Tool capability set bound to a capability token.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "tools")]
pub enum ToolScope {
    #[default]
    DenyAll,
    AllowList(BTreeSet<String>),
    AllExceptDenied(BTreeSet<String>),
}

impl<'de> Deserialize<'de> for ToolScope {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ScopeVisitor;
        impl<'de> serde::de::Visitor<'de> for ScopeVisitor {
            type Value = ToolScope;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a ToolScope object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut kind: Option<String> = None;
                let mut tools: Option<BTreeSet<String>> = None;
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "kind" => kind = Some(map.next_value()?),
                        "tools" => tools = Some(map.next_value()?),
                        _ => {
                            let _ignored: serde::de::IgnoredAny = map.next_value()?;
                        }
                    }
                }
                match kind.as_deref() {
                    Some("deny_all") => Ok(ToolScope::DenyAll),
                    Some("allow_list") => Ok(ToolScope::AllowList(
                        tools.ok_or_else(|| serde::de::Error::missing_field("tools"))?,
                    )),
                    Some("all_except_denied") => Ok(ToolScope::AllExceptDenied(
                        tools.ok_or_else(|| serde::de::Error::missing_field("tools"))?,
                    )),
                    Some(other) => Err(serde::de::Error::unknown_variant(
                        other,
                        &["deny_all", "allow_list", "all_except_denied"],
                    )),
                    None => Err(serde::de::Error::missing_field("kind")),
                }
            }
        }
        deserializer.deserialize_map(ScopeVisitor)
    }
}

impl ToolScope {
    /// Returns `true` when a tool identified by `tool_name` and `permission_key` is allowed.
    pub fn allows(&self, tool_name: &str, permission_key: &str) -> bool {
        match self {
            Self::DenyAll => false,
            Self::AllowList(allowed) => allowed.contains(tool_name),
            Self::AllExceptDenied(denied) => {
                !denied.contains(tool_name) && !denied.contains(permission_key)
            }
        }
    }

    /// Returns `true` when `self` is strictly no wider than `parent`.
    pub fn is_subset_of(&self, parent: &Self) -> bool {
        match (self, parent) {
            (Self::DenyAll, _) => true,
            (Self::AllowList(child), Self::AllowList(par)) => child.is_subset(par),
            (Self::AllowList(child), Self::AllExceptDenied(par_denied)) => {
                child.iter().all(|t| !par_denied.contains(t))
            }
            (Self::AllExceptDenied(child_denied), Self::AllExceptDenied(par_denied)) => {
                par_denied.is_subset(child_denied)
            }
            (Self::AllowList(_) | Self::AllExceptDenied(_), Self::DenyAll)
            | (Self::AllExceptDenied(_), Self::AllowList(_)) => false,
        }
    }

    /// Returns the strict intersection of `self` and `other` (never wider than either).
    #[must_use]
    pub fn intersect(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::DenyAll, _) | (_, Self::DenyAll) => Self::DenyAll,
            (Self::AllowList(a), Self::AllowList(b)) => {
                let inter: BTreeSet<String> = a.intersection(b).cloned().collect();
                if inter.is_empty() {
                    Self::DenyAll
                } else {
                    Self::AllowList(inter)
                }
            }
            (Self::AllowList(allowed), Self::AllExceptDenied(denied))
            | (Self::AllExceptDenied(denied), Self::AllowList(allowed)) => {
                let kept: BTreeSet<String> = allowed
                    .iter()
                    .filter(|t| !denied.contains(*t))
                    .cloned()
                    .collect();
                if kept.is_empty() {
                    Self::DenyAll
                } else {
                    Self::AllowList(kept)
                }
            }
            (Self::AllExceptDenied(a), Self::AllExceptDenied(b)) => {
                Self::AllExceptDenied(a.union(b).cloned().collect())
            }
        }
    }
}
