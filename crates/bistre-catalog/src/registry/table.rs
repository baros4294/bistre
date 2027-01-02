//! Provider-scoped catalog lookup, gap-merge snapshot table, and media extras.

use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap};

use bistre_protocol::{ProviderDialect, ProviderProfile};

use super::ModelRates;

/// One model as one source lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogEntry {
    /// The provider the source lists it under (`openrouter`, `openai`, `azure`), if any.
    pub namespace: Option<String>,
    pub id: String,
    pub rates: ModelRates,
    pub extras: ModelExtras,
}

/// What a media model lets the user pick, as the catalog lists it. Empty means the model
/// offers no choice the catalog names (the provider's default applies).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ModelExtras {
    /// The first voice the source names for a speech model.
    pub voice: Option<String>,
    /// Picture shapes (`16:9`, `9:19.5`); `auto` is left out (it is the default).
    pub aspect_ratios: Vec<String>,
    /// Output sizes (`1K`, `2K`, `720p`).
    pub resolutions: Vec<String>,
    /// Video lengths in seconds.
    pub durations_s: Vec<u32>,
}

impl ModelExtras {
    fn fill_gaps(&mut self, other: &Self) {
        if self.voice.is_none() {
            self.voice.clone_from(&other.voice);
        }
        for (mine, theirs) in [
            (&mut self.aspect_ratios, &other.aspect_ratios),
            (&mut self.resolutions, &other.resolutions),
        ] {
            if mine.is_empty() {
                mine.clone_from(theirs);
            }
        }
        if self.durations_s.is_empty() {
            self.durations_s.clone_from(&other.durations_s);
        }
    }

    fn is_empty(&self) -> bool {
        self == &Self::default()
    }
}

/// Which catalog namespace a provider is billed under: `gemini` for the Gemini dialect,
/// else the second-to-last label of its API host (`api.deepseek.com` -> `deepseek`), which
/// matches a namespace exactly or as `<label>_...` (`api.together.xyz` -> `together_ai`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CatalogScope {
    label: Option<String>,
}

impl CatalogScope {
    /// No provider: plain and maker ids only.
    pub const ANY: Self = Self { label: None };

    #[must_use]
    pub fn of(provider: &ProviderProfile) -> Self {
        if provider.dialect == ProviderDialect::GoogleGemini {
            return Self {
                label: Some("gemini".to_owned()),
            };
        }
        let host =
            bistre_protocol::url_parse::Url::parse(provider.base_url.trim()).map_or(None, |u| {
                u.host_str()
                    .map(str::to_ascii_lowercase)
                    .filter(|h| h.parse::<std::net::IpAddr>().is_err() && !h.starts_with('['))
            });
        let label = host.and_then(|h| {
            let mut labels = h.rsplit('.');
            labels.next();
            labels.next().map(str::to_owned)
        });
        Self { label }
    }
}

fn normalize_id(id: &str) -> Cow<'_, str> {
    let trimmed = id.trim();
    if trimmed.bytes().any(|b| b.is_ascii_uppercase()) {
        Cow::Owned(trimmed.to_ascii_lowercase())
    } else {
        Cow::Borrowed(trimmed)
    }
}

fn short_id(full: &str) -> &str {
    full.rsplit('/').next().unwrap_or(full)
}

/// Key prefix of the last-resort tier: any source's entry by its id without prefix.
const ANY_SHORT: &str = "~";

/// Immutable snapshot of known models.
#[derive(Debug, Clone, Default)]
pub struct RateTable {
    pub(crate) rates: HashMap<String, ModelRates>,
    pub(crate) extras: HashMap<String, ModelExtras>,
    pub(crate) namespaces: BTreeSet<String>,
}

impl RateTable {
    fn put_ref(&mut self, key: &str, rates: &ModelRates) {
        if let Some(known) = self.rates.get_mut(key) {
            known.fill_gaps(rates);
        } else {
            self.rates.insert(key.to_owned(), rates.clone());
        }
    }

    fn put_extras_ref(&mut self, key: &str, extras: &ModelExtras) {
        if let Some(known) = self.extras.get_mut(key) {
            known.fill_gaps(extras);
        } else {
            self.extras.insert(key.to_owned(), extras.clone());
        }
    }

    /// Fills gaps only: a key already present keeps its earlier rate.
    ///
    /// Keys: `<namespace>:<id>` (the id without the namespace's own prefix), the plain id,
    /// the maker's id without its `vendor/` prefix (from `OpenRouter`, whose ids are
    /// `maker/model` at the maker's price, or unprefixed ids), and `~<id without prefix>`
    /// as the last resort.
    pub fn merge_gaps(&mut self, entries: Vec<CatalogEntry>) {
        let mut scratch = String::new();
        for entry in entries {
            let full = normalize_id(&entry.id);
            let short = short_id(&full);
            if !entry.extras.is_empty() {
                self.put_extras_ref(&full, &entry.extras);
                if short != full.as_ref() {
                    self.put_extras_ref(short, &entry.extras);
                }
            }
            let openrouter = entry.namespace.as_deref() == Some("openrouter");
            if let Some(ns) = &entry.namespace {
                let own = full
                    .strip_prefix(ns.as_str())
                    .and_then(|rest| rest.strip_prefix('/'))
                    .unwrap_or(&full);
                scratch.clear();
                scratch.push_str(ns);
                scratch.push(':');
                scratch.push_str(own);
                self.put_ref(&scratch, &entry.rates);
                if !self.namespaces.contains(ns.as_str()) {
                    self.namespaces.insert(ns.clone());
                }
            }
            self.put_ref(&full, &entry.rates);
            // `~vendor/x` ids on OpenRouter are moving aliases, never a maker's own id.
            let alias = full.starts_with('~');
            let maker = (openrouter && !alias) || !full.contains('/');
            if maker && short != full.as_ref() {
                self.put_ref(short, &entry.rates);
            }
            if !alias {
                scratch.clear();
                scratch.push_str(ANY_SHORT);
                scratch.push_str(short);
                self.put_ref(&scratch, &entry.rates);
            }
        }
        self.rates.shrink_to_fit();
        self.extras.shrink_to_fit();
    }

    /// Merges omitted entries from `old` into `self` in place without cloning `self`.
    pub(super) fn merge_fallback_from(&mut self, old: &Self) {
        for (id, prev) in &old.rates {
            if !self.rates.contains_key(id) {
                self.rates.insert(id.clone(), prev.clone());
            }
        }
        for (id, prev) in &old.extras {
            if !self.extras.contains_key(id) {
                self.extras.insert(id.clone(), prev.clone());
            }
        }
        for ns in &old.namespaces {
            if !self.namespaces.contains(ns) {
                self.namespaces.insert(ns.clone());
            }
        }
        self.rates.shrink_to_fit();
        self.extras.shrink_to_fit();
    }

    /// A refresh's prices replace what was known; ids the catalog omitted this time keep their
    /// old price, so a partial response does not lose prices.
    #[must_use]
    pub fn refreshed_from(&self, fresh: &Self) -> Self {
        let mut next = fresh.clone();
        next.merge_fallback_from(self);
        next
    }

    fn namespace_of(&self, scope: &CatalogScope) -> Option<&str> {
        let label = scope.label.as_deref()?;
        if let Some(ns) = self.namespaces.get(label) {
            return Some(ns);
        }
        self.namespaces
            .iter()
            .find(|ns| {
                ns.strip_prefix(label)
                    .is_some_and(|rest| rest.starts_with('_'))
            })
            .map(String::as_str)
    }

    fn probe_into(&self, merged: &mut Option<ModelRates>, key: &str) {
        if let Some(found) = self.rates.get(key) {
            match merged {
                Some(rates) => rates.fill_gaps(found),
                None => *merged = Some(found.clone()),
            }
        }
    }

    fn probe_joined_into(
        &self,
        merged: &mut Option<ModelRates>,
        prefix: &str,
        sep: &str,
        suffix: &str,
    ) {
        let total = prefix
            .len()
            .saturating_add(sep.len())
            .saturating_add(suffix.len());
        let mut stack = [0_u8; 160];
        if total <= stack.len() {
            let p_end = prefix.len();
            let s_end = p_end + sep.len();
            if let Some(a) = stack.get_mut(..p_end) {
                a.copy_from_slice(prefix.as_bytes());
            }
            if let Some(b) = stack.get_mut(p_end..s_end) {
                b.copy_from_slice(sep.as_bytes());
            }
            if let Some(c) = stack.get_mut(s_end..total) {
                c.copy_from_slice(suffix.as_bytes());
            }
            if let Ok(key) = core::str::from_utf8(stack.get(..total).unwrap_or(&[])) {
                self.probe_into(merged, key);
                return;
            }
        }
        let mut owned = String::with_capacity(total);
        owned.push_str(prefix);
        owned.push_str(sep);
        owned.push_str(suffix);
        self.probe_into(merged, &owned);
    }

    /// The scoped entry first, then the plain id, the maker's id, and the last resort; each
    /// later match only fills fields the earlier one lacks.
    pub fn lookup(&self, scope: &CatalogScope, model: &str) -> Option<ModelRates> {
        let full = normalize_id(model);
        let short = short_id(&full);
        let mut merged: Option<ModelRates> = None;
        if let Some(ns) = self.namespace_of(scope) {
            let own = full
                .strip_prefix(ns)
                .and_then(|rest| rest.strip_prefix('/'))
                .unwrap_or(&full);
            self.probe_joined_into(&mut merged, ns, ":", own);
            if short != own {
                self.probe_joined_into(&mut merged, ns, ":", short);
            }
        }
        self.probe_into(&mut merged, &full);
        if short != full.as_ref() {
            self.probe_into(&mut merged, short);
        }
        self.probe_joined_into(&mut merged, ANY_SHORT, "", short);
        merged
    }

    /// The voice and media choices the catalog lists for `model` (by its id, else the
    /// maker's id without prefix).
    pub fn extras(&self, model: &str) -> Option<&ModelExtras> {
        let full = normalize_id(model);
        self.extras.get(full.as_ref()).or_else(|| {
            let short = short_id(&full);
            (short != full.as_ref())
                .then(|| self.extras.get(short))
                .flatten()
        })
    }

    /// The first voice the catalog names for a speech model.
    pub fn voice(&self, model: &str) -> Option<&str> {
        self.extras(model)?.voice.as_deref()
    }
}
