//! Keyless public JSON/Atom search backends (`DuckDuckGo` Instant Answer, Hacker News Algolia,
//! `StackExchange` v2.3, GitHub public search, arXiv Atom, `OpenAlex`), Reciprocal Rank Fusion
//! (`RRF`, `k = 60`), canonical URL deduplication, and bounded in-memory search LRU cache.

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use bistre_protocol::lock_or_recover;
use regex::Regex;
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue, USER_AGENT};
use serde_json::Value;

use crate::ssrf::PublicWebTransport;
use crate::web_search::{SearchHit, clip_snippet};
use crate::web_tools::strip_html_tags;

const DDG_IA_BASE: &str = "https://api.duckduckgo.com/";
const HN_ALGOLIA_BASE: &str = "https://hn.algolia.com/api/v1/search";
const STACKEXCHANGE_BASE: &str = "https://api.stackexchange.com/2.3/search/advanced";
const GITHUB_REPOS_BASE: &str = "https://api.github.com/search/repositories";
const ARXIV_ATOM_BASE: &str = "https://export.arxiv.org/api/query";
const OPENALEX_WORKS_BASE: &str = "https://api.openalex.org/works";

const ENGINE_RESPONSE_MAX_BYTES: usize = 512 * 1024;
const RRF_K: u64 = 60;
const MAX_SEARCH_CACHE_ENTRIES: usize = 64;
const SEARCH_CACHE_TTL: Duration = Duration::from_secs(600);

/// Optional search focus passed by the model (`general`, `code`, or `papers`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub(crate) enum SearchTopic {
    #[default]
    General,
    Code,
    Papers,
}

impl SearchTopic {
    pub(crate) fn parse(raw: Option<&str>) -> Self {
        match raw.map_or_default(str::trim).to_ascii_lowercase().as_str() {
            "code" | "dev" | "programming" => Self::Code,
            "papers" | "academic" | "science" | "arxiv" => Self::Papers,
            _ => Self::General,
        }
    }

    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::General => "general",
            Self::Code => "code",
            Self::Papers => "papers",
        }
    }
}

#[derive(Default)]
struct SearchCacheState {
    order: VecDeque<String>,
    entries: HashMap<String, (Instant, &'static str, Vec<SearchHit>)>,
}

fn search_cache() -> &'static Mutex<SearchCacheState> {
    static CACHE: OnceLock<Mutex<SearchCacheState>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(SearchCacheState::default()))
}

pub(crate) fn cache_lookup(key: &str) -> Option<(&'static str, Vec<SearchHit>)> {
    let mut guard = lock_or_recover(search_cache(), "web_search_cache");
    let now = Instant::now();
    if let Some((stored_at, src, hits)) = guard.entries.get(key) {
        if now.duration_since(*stored_at) < SEARCH_CACHE_TTL {
            return Some((*src, hits.clone()));
        }
        guard.entries.remove(key);
        guard.order.retain(|k| k != key);
    }
    None
}

pub(crate) fn cache_store(key: String, source: &'static str, hits: &[SearchHit]) {
    if hits.is_empty() {
        return;
    }
    let mut guard = lock_or_recover(search_cache(), "web_search_cache");
    let now = Instant::now();
    guard.order.retain(|k| k != &key);
    while guard.order.len() >= MAX_SEARCH_CACHE_ENTRIES {
        if let Some(evicted) = guard.order.pop_front() {
            guard.entries.remove(&evicted);
        }
    }
    guard.order.push_back(key.clone());
    guard.entries.insert(key, (now, source, hits.to_vec()));
}

fn api_headers(accept: &'static str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static(accept));
    headers.insert(
        USER_AGENT,
        HeaderValue::from_static("Bistre/1.0 (https://github.com/baros4294/bistre)"),
    );
    headers
}

/// Canonicalizes a URL for deduplication: lowercases scheme/host, strips `www.`, tracking query
/// parameters (`utm_*`, `fbclid`, `gclid`, `ref`), fragments, and trailing slashes.
#[must_use]
pub(crate) fn canonical_url_key(raw: &str) -> String {
    let Ok(mut parsed) = reqwest::Url::parse(raw.trim()) else {
        return raw.trim().trim_end_matches('/').to_ascii_lowercase();
    };
    parsed.set_fragment(None);
    let kept_pairs: Vec<(String, String)> = parsed
        .query_pairs()
        .filter(|(k, _)| {
            let lower = k.to_ascii_lowercase();
            !lower.starts_with("utm_")
                && !matches!(lower.as_str(), "fbclid" | "gclid" | "mc_cid" | "mc_eid")
        })
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    if kept_pairs.is_empty() {
        parsed.set_query(None);
    } else {
        let mut pairs = parsed.query_pairs_mut();
        pairs.clear();
        for (k, v) in kept_pairs {
            pairs.append_pair(&k, &v);
        }
    }
    let host = parsed.host_str().unwrap_or_default().to_ascii_lowercase();
    let clean_host = host.strip_prefix("www.").unwrap_or(&host);
    let path = parsed.path().trim_end_matches('/');
    let query = parsed.query().map_or_else(String::new, |q| format!("?{q}"));
    format!("{}://{clean_host}{path}{query}", parsed.scheme())
}

/// Fuses multiple ranked hit lists via Reciprocal Rank Fusion (`k = 60`), deduplicating by
/// canonical URL and keeping the richest snippet.
#[must_use]
pub(crate) fn fuse_rrf(lists: &[Vec<SearchHit>], limit: usize) -> Vec<SearchHit> {
    let mut scores: HashMap<String, u64> = HashMap::new();
    let mut best: HashMap<String, SearchHit> = HashMap::new();
    for list in lists {
        for (rank, hit) in list.iter().enumerate() {
            let key = canonical_url_key(&hit.url);
            if key.is_empty() {
                continue;
            }
            // Fixed-point RRF weight scaled by 1_000_000 to avoid floating-point nondeterminism.
            let rank_u64 = u64::try_from(rank).unwrap_or(u64::MAX / 2);
            let add = 1_000_000_u64 / (RRF_K.saturating_add(rank_u64).saturating_add(1));
            *scores.entry(key.clone()).or_insert(0) += add;
            match best.get_mut(&key) {
                Some(existing) if existing.snippet.len() < hit.snippet.len() => {
                    existing.snippet.clone_from(&hit.snippet);
                }
                None => {
                    best.insert(key, hit.clone());
                }
                Some(_) => {}
            }
        }
    }
    let mut ranked: Vec<(u64, String)> = scores.into_iter().map(|(k, s)| (s, k)).collect();
    ranked.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    ranked
        .into_iter()
        .take(limit)
        .filter_map(|(_, k)| best.remove(&k))
        .collect()
}

/// Queries topic-matched official keyless JSON/Atom APIs concurrently and fuses them via RRF.
pub(crate) async fn query_structured_keyless(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
    topic: SearchTopic,
) -> Vec<SearchHit> {
    match topic {
        SearchTopic::Papers => {
            let (arxiv, openalex) = tokio::join!(
                query_arxiv(web, encoded_query, limit),
                query_openalex(web, encoded_query, limit),
            );
            fuse_rrf(&[arxiv, openalex], limit)
        }
        SearchTopic::Code => {
            let (gh, se, hn) = tokio::join!(
                query_github_repos(web, encoded_query, limit),
                query_stackexchange(web, encoded_query, limit),
                query_hn_algolia(web, encoded_query, limit),
            );
            fuse_rrf(&[gh, se, hn], limit)
        }
        SearchTopic::General => {
            let (ddg_ia, hn) = tokio::join!(
                query_ddg_instant_answer(web, encoded_query, limit),
                query_hn_algolia(web, encoded_query, limit),
            );
            fuse_rrf(&[ddg_ia, hn], limit)
        }
    }
}

async fn query_ddg_instant_answer(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url = format!("{DDG_IA_BASE}?q={encoded_query}&format=json&no_html=1&skip_disambig=1");
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/json"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_ddg_instant_json(&fetched.body, limit)
}

async fn query_hn_algolia(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url = format!("{HN_ALGOLIA_BASE}?query={encoded_query}&tags=story&hitsPerPage={limit}");
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/json"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_hn_algolia_json(&fetched.body, limit)
}

async fn query_stackexchange(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url = format!(
        "{STACKEXCHANGE_BASE}?order=desc&sort=relevance&site=stackoverflow&pagesize={limit}&q={encoded_query}"
    );
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/json"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_stackexchange_json(&fetched.body, limit)
}

async fn query_github_repos(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url = format!("{GITHUB_REPOS_BASE}?q={encoded_query}&per_page={limit}");
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/vnd.github+json"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_github_repos_json(&fetched.body, limit)
}

async fn query_arxiv(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url =
        format!("{ARXIV_ATOM_BASE}?search_query=all:{encoded_query}&start=0&max_results={limit}");
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/atom+xml"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_arxiv_atom(&String::from_utf8_lossy(&fetched.body), limit)
}

async fn query_openalex(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let url = format!("{OPENALEX_WORKS_BASE}?search={encoded_query}&per-page={limit}");
    let Ok(fetched) = web
        .get_with_headers(
            &url,
            &api_headers("application/json"),
            ENGINE_RESPONSE_MAX_BYTES,
        )
        .await
    else {
        return Vec::new();
    };
    if !(200..300).contains(&fetched.status) {
        return Vec::new();
    }
    parse_openalex_json(&fetched.body, limit)
}

pub(crate) fn parse_ddg_instant_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    let heading = val
        .get("Heading")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    let abstract_url = val
        .get("AbstractURL")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    let abstract_text = val
        .get("AbstractText")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if !heading.is_empty() && !abstract_url.is_empty() {
        hits.push(SearchHit {
            title: heading.to_owned(),
            url: abstract_url.to_owned(),
            snippet: clip_snippet(abstract_text),
        });
    }
    if let Some(topics) = val.get("RelatedTopics").and_then(Value::as_array) {
        for item in topics {
            if hits.len() >= limit {
                break;
            }
            let url = item
                .get("FirstURL")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let text = item
                .get("Text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if url.is_empty() || text.is_empty() {
                continue;
            }
            let title: String = text
                .split(" - ")
                .next()
                .unwrap_or(text)
                .chars()
                .take(120)
                .collect();
            hits.push(SearchHit {
                title,
                url: url.to_owned(),
                snippet: clip_snippet(text),
            });
        }
    }
    hits.truncate(limit);
    hits
}

pub(crate) fn parse_hn_algolia_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(items) = val.get("hits").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items.iter().take(limit) {
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let object_id = item.get("objectID").and_then(Value::as_str).unwrap_or("");
        let url = item
            .get("url")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|u| !u.is_empty())
            .map_or_else(
                || format!("https://news.ycombinator.com/item?id={object_id}"),
                ToOwned::to_owned,
            );
        if title.is_empty() || url.ends_with("id=") {
            continue;
        }
        let points = item.get("points").and_then(Value::as_u64).unwrap_or(0);
        let comments = item
            .get("num_comments")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        hits.push(SearchHit {
            title: title.to_owned(),
            url,
            snippet: format!("HN: {points} points, {comments} comments"),
        });
    }
    hits
}

pub(crate) fn parse_stackexchange_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(items) = val.get("items").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items.iter().take(limit) {
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .map_or_default(crate::web_tools::decode_html_entities);
        let link = item
            .get("link")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if title.trim().is_empty() || link.is_empty() {
            continue;
        }
        let score = item.get("score").and_then(Value::as_i64).unwrap_or(0);
        let answered = item
            .get("is_answered")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        hits.push(SearchHit {
            title: title.trim().to_owned(),
            url: link.to_owned(),
            snippet: format!(
                "StackOverflow: score {score}, {}",
                if answered { "answered" } else { "open" }
            ),
        });
    }
    hits
}

pub(crate) fn parse_github_repos_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(items) = val.get("items").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items.iter().take(limit) {
        let name = item
            .get("full_name")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let url = item
            .get("html_url")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if name.is_empty() || url.is_empty() {
            continue;
        }
        let desc = item
            .get("description")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let stars = item
            .get("stargazers_count")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let snippet = if desc.is_empty() {
            format!("GitHub repo ({stars} stars)")
        } else {
            clip_snippet(&format!("{desc} ({stars} stars)"))
        };
        hits.push(SearchHit {
            title: name.to_owned(),
            url: url.to_owned(),
            snippet,
        });
    }
    hits
}

pub(crate) fn parse_arxiv_atom(xml: &str, limit: usize) -> Vec<SearchHit> {
    let Ok(entry_re) = Regex::new(r"(?is)<entry>(.*?)</entry>") else {
        return Vec::new();
    };
    let Ok(id_re) = Regex::new(r"(?is)<id>(.*?)</id>") else {
        return Vec::new();
    };
    let Ok(title_re) = Regex::new(r"(?is)<title>(.*?)</title>") else {
        return Vec::new();
    };
    let Ok(sum_re) = Regex::new(r"(?is)<summary>(.*?)</summary>") else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for cap in entry_re.captures_iter(xml).take(limit) {
        let block = cap.get(1).map_or("", |m| m.as_str());
        let url = id_re
            .captures(block)
            .and_then(|c| c.get(1))
            .map_or("", |m| m.as_str())
            .trim();
        let title = title_re
            .captures(block)
            .and_then(|c| c.get(1))
            .map_or_else(String::new, |m| strip_html_tags(m.as_str()));
        let summary = sum_re
            .captures(block)
            .and_then(|c| c.get(1))
            .map_or_else(String::new, |m| strip_html_tags(m.as_str()));
        if title.is_empty() || url.is_empty() {
            continue;
        }
        hits.push(SearchHit {
            title,
            url: url.to_owned(),
            snippet: clip_snippet(&summary),
        });
    }
    hits
}

pub(crate) fn parse_openalex_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(items) = val.get("results").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items.iter().take(limit) {
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let url = item
            .get("doi")
            .and_then(Value::as_str)
            .or_else(|| item.get("id").and_then(Value::as_str))
            .unwrap_or("")
            .trim();
        if title.is_empty() || url.is_empty() {
            continue;
        }
        let year = item
            .get("publication_year")
            .and_then(Value::as_u64)
            .map_or_else(String::new, |y| format!("{y}"));
        let cited = item
            .get("cited_by_count")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        hits.push(SearchHit {
            title: title.to_owned(),
            url: url.to_owned(),
            snippet: format!("OpenAlex ({year}, {cited} citations)"),
        });
    }
    hits
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rrf_fuses_and_deduplicates_canonical_urls() {
        let a = vec![
            SearchHit {
                title: "Rust".to_owned(),
                url: "https://www.rust-lang.org/?utm_source=test#top".to_owned(),
                snippet: "Short".to_owned(),
            },
            SearchHit {
                title: "Only A".to_owned(),
                url: "https://a.example/page/".to_owned(),
                snippet: "From A".to_owned(),
            },
        ];
        let b = vec![SearchHit {
            title: "Rust Lang".to_owned(),
            url: "https://rust-lang.org".to_owned(),
            snippet: "A much richer snippet about Rust".to_owned(),
        }];
        let fused = fuse_rrf(&[a, b], 5);
        assert_eq!(fused.len(), 2);
        assert_eq!(canonical_url_key(&fused[0].url), "https://rust-lang.org");
        assert_eq!(fused[0].snippet, "A much richer snippet about Rust");
    }

    #[test]
    fn parsers_decode_arxiv_openalex_github_hn_and_stackexchange() {
        let atom = r"<feed><entry><id>https://arxiv.org/abs/2612.02442</id><title>Freehand Paper</title><summary>Minimal harness study.</summary></entry></feed>";
        let ax = parse_arxiv_atom(atom, 5);
        assert_eq!(ax.len(), 1);
        assert_eq!(ax[0].title, "Freehand Paper");

        let oa = br#"{"results":[{"title":"Scaling Laws","doi":"https://doi.org/10.1/a","publication_year":2026,"cited_by_count":42}]}"#;
        let o = parse_openalex_json(oa, 5);
        assert_eq!(o.len(), 1);
        assert!(o[0].snippet.contains("42 citations"));

        let gh = br#"{"items":[{"full_name":"org/repo","html_url":"https://github.com/org/repo","description":"Fast tool","stargazers_count":99}]}"#;
        let g = parse_github_repos_json(gh, 5);
        assert_eq!(g.len(), 1);
        assert!(g[0].snippet.contains("99 stars"));

        let hn = br#"{"hits":[{"title":"Show HN","objectID":"123","url":"https://ex.com","points":50,"num_comments":12}]}"#;
        let h = parse_hn_algolia_json(hn, 5);
        assert_eq!(h.len(), 1);
        assert!(h[0].snippet.contains("50 points"));

        let se = br#"{"items":[{"title":"A &amp; B","link":"https://stackoverflow.com/q/1","score":7,"is_answered":true}]}"#;
        let s = parse_stackexchange_json(se, 5);
        assert_eq!(s.len(), 1);
        assert_eq!(s[0].title, "A & B");
    }
}
