"""Cargo workspace discovery, Android target cfg parsing, and crate graphs.

Dependencies: Python standard library only.
"""

from __future__ import annotations

import collections
import pathlib
import re
from typing import Any, Dict, List, NamedTuple, Set

try:
    import tomllib
except ImportError:  # pragma: no cover (Python 3.11+ provides tomllib in stdlib)
    tomllib = None  # type: ignore[assignment]

DEFAULT_RUST_CRATES: Dict[str, Dict[str, Any]] = {
    "bistre-protocol-macros": {
        "rel_dir": "crates/bistre-protocol-macros",
        "workspace_deps": [],
    },
    "bistre-protocol": {
        "rel_dir": "crates/bistre-protocol",
        "workspace_deps": ["bistre-protocol-macros"],
    },
    "bistre-crypto": {
        "rel_dir": "crates/bistre-crypto",
        "workspace_deps": ["bistre-protocol"],
    },
    "bistre-ipc-client": {
        "rel_dir": "crates/bistre-ipc-client",
        "workspace_deps": ["bistre-protocol", "bistre-crypto"],
    },
    "bistre-storage": {
        "rel_dir": "crates/bistre-storage",
        "workspace_deps": ["bistre-protocol", "bistre-crypto"],
    },
    "bistre-core": {
        "rel_dir": "crates/bistre-core",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
        ],
        "android_workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-storage",
        ],
    },
    "bistre-ffi": {
        "rel_dir": "crates/bistre-ffi",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
            "bistre-core",
        ],
        "android_workspace_deps": [
            "bistre-protocol",
            "bistre-core",
        ],
    },
    "bistre-daemon": {
        "rel_dir": "crates/bistre-daemon",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
            "bistre-core",
        ],
    },
    "bistre-tool": {
        "rel_dir": "tools/bistre-tool",
        "workspace_deps": [],
    },
}

ANDROID_ROOT_CRATE = "bistre-ffi"
ANDROID_ROOT_FEATURES: tuple[str, ...] = ("in-process-engine",)

ANDROID_PERF_CARGO_CRATES: Set[str] = {
    "bistre-ffi",
    "bistre-core",
    "bistre-crypto",
    "bistre-storage",
    "bistre-protocol",
    "bistre-protocol-macros",
}

_CFG_TOKEN_RE = re.compile(r'\s*(?:([(),=])|"([^"]*)"|([A-Za-z_][A-Za-z0-9_]*)|(\S))')


class _WorkspaceDepEdge(NamedTuple):
    dep_key: str
    target_crate: str
    optional: bool
    default_features: bool
    features: tuple[str, ...]


def _expand_member_patterns(repo_root: pathlib.Path, patterns: List[str]) -> List[pathlib.Path]:
    matched: List[pathlib.Path] = []
    for raw in patterns:
        if not isinstance(raw, str) or not raw.strip():
            continue
        pattern = raw.strip()
        if any(ch in pattern for ch in "*?["):
            matched.extend(p for p in sorted(repo_root.glob(pattern)) if p.is_dir())
        else:
            cand = repo_root / pattern
            if cand.is_dir():
                matched.append(cand)
    return matched


def _parse_android_cfg_expr(tokens: List[tuple[str, str]], pos: int) -> tuple[bool | None, int]:
    if pos >= len(tokens):
        raise ValueError("unexpected end of cfg expression")
    kind, val = tokens[pos]
    if kind != "ident":
        raise ValueError(f"expected identifier, got {val!r}")
    pos += 1
    if pos < len(tokens) and tokens[pos] == ("punct", "("):
        pos += 1
        args: List[bool | None] = []
        while pos < len(tokens) and tokens[pos] != ("punct", ")"):
            arg_val, pos = _parse_android_cfg_expr(tokens, pos)
            args.append(arg_val)
            if pos < len(tokens) and tokens[pos] == ("punct", ","):
                pos += 1
        if pos >= len(tokens) or tokens[pos] != ("punct", ")"):
            raise ValueError("unclosed parenthesis in cfg expression")
        pos += 1
        if val == "not" and len(args) == 1:
            return (None if args[0] is None else not args[0]), pos
        if val == "all":
            if any(a is False for a in args):
                return False, pos
            return (True if all(a is True for a in args) else None), pos
        if val == "any":
            if any(a is True for a in args):
                return True, pos
            return (False if all(a is False for a in args) else None), pos
        return None, pos
    if pos < len(tokens) and tokens[pos] == ("punct", "="):
        pos += 1
        if pos >= len(tokens) or tokens[pos][0] != "str":
            raise ValueError("expected string literal after '='")
        rhs = tokens[pos][1]
        pos += 1
        if val == "target_os":
            return rhs == "android", pos
        if val == "target_family":
            return rhs == "unix", pos
        if val == "target_env":
            return rhs == "", pos
        return None, pos
    if val in ("unix", "android"):
        return True, pos
    if val in ("windows", "macos", "ios", "linux", "wasm"):
        return False, pos
    return None, pos


def _cfg_matches_android(target_spec: str) -> bool:
    """Return False only when a Cargo `[target.<spec>]` table provably cannot match Android."""
    spec = target_spec.strip()
    if not spec:
        return True
    if not spec.startswith("cfg("):
        return "android" in spec.lower()
    if not spec.endswith(")"):
        return True
    inner = spec[4:-1]
    tokens: List[tuple[str, str]] = []
    for match in _CFG_TOKEN_RE.finditer(inner):
        punct, string_lit, ident, bad = match.groups()
        if bad is not None:
            return True
        if punct is not None:
            tokens.append(("punct", punct))
        elif string_lit is not None:
            tokens.append(("str", string_lit))
        elif ident is not None:
            tokens.append(("ident", ident))
    if not tokens:
        return True
    try:
        result, end_pos = _parse_android_cfg_expr(tokens, 0)
    except ValueError:
        return True
    if end_pos != len(tokens):
        return True
    return result is not False


def _iter_dep_tables(
    manifest_data: Dict[str, Any],
    *,
    android_only: bool = False,
) -> List[Dict[str, Any]]:
    sections = (
        ("dependencies", "build-dependencies")
        if android_only
        else ("dependencies", "dev-dependencies", "build-dependencies")
    )
    tables: List[Dict[str, Any]] = []
    for section in sections:
        tbl = manifest_data.get(section)
        if isinstance(tbl, dict):
            tables.append(tbl)
    targets = manifest_data.get("target")
    if isinstance(targets, dict):
        for target_spec, cfg_table in targets.items():
            if not isinstance(cfg_table, dict):
                continue
            if android_only and isinstance(target_spec, str) and not _cfg_matches_android(target_spec):
                continue
            for section in sections:
                tbl = cfg_table.get(section)
                if isinstance(tbl, dict):
                    tables.append(tbl)
    return tables


def _spec_default_features(spec: Dict[str, Any], fallback: bool = True) -> bool:
    if "default-features" in spec:
        return bool(spec["default-features"])
    if "default_features" in spec:
        return bool(spec["default_features"])
    return fallback


def _spec_features(spec: Dict[str, Any]) -> List[str]:
    raw = spec.get("features")
    if not isinstance(raw, list):
        return []
    return [item for item in raw if isinstance(item, str) and item]


def _extract_workspace_dep_edges(
    manifest_data: Dict[str, Any],
    ws_deps: Dict[str, Any],
    crate_names: Set[str],
    *,
    android_only: bool = False,
) -> List[_WorkspaceDepEdge]:
    edges: List[_WorkspaceDepEdge] = []
    for table in _iter_dep_tables(manifest_data, android_only=android_only):
        for dep_key, dep_spec in table.items():
            if not isinstance(dep_spec, dict):
                continue
            target_name: str | None = None
            ws_spec: Dict[str, Any] | None = None
            if "path" in dep_spec:
                pkg_override = dep_spec.get("package")
                target_name = pkg_override if isinstance(pkg_override, str) else dep_key
            elif dep_spec.get("workspace") is True:
                raw_ws_spec = ws_deps.get(dep_key)
                if isinstance(raw_ws_spec, dict) and "path" in raw_ws_spec:
                    ws_spec = raw_ws_spec
                    pkg_override = raw_ws_spec.get("package")
                    target_name = pkg_override if isinstance(pkg_override, str) else dep_key
            if not target_name or target_name not in crate_names:
                continue
            ws_default = _spec_default_features(ws_spec) if ws_spec is not None else True
            default_features = _spec_default_features(dep_spec, fallback=ws_default)
            merged_features: List[str] = []
            if ws_spec is not None:
                merged_features.extend(_spec_features(ws_spec))
            merged_features.extend(_spec_features(dep_spec))
            edges.append(
                _WorkspaceDepEdge(
                    dep_key=dep_key,
                    target_crate=target_name,
                    optional=dep_spec.get("optional") is True,
                    default_features=default_features,
                    features=tuple(dict.fromkeys(merged_features)),
                )
            )
    return edges


def _extract_workspace_deps(
    manifest_data: Dict[str, Any],
    ws_deps: Dict[str, Any],
    crate_names: Set[str],
) -> List[str]:
    return sorted(
        {edge.target_crate for edge in _extract_workspace_dep_edges(manifest_data, ws_deps, crate_names)}
    )


def _parse_manifest_features(manifest_data: Dict[str, Any]) -> tuple[Dict[str, List[str]], Set[str]]:
    raw_features = manifest_data.get("features")
    if not isinstance(raw_features, dict):
        return {}, set()
    features_table: Dict[str, List[str]] = {}
    explicit_dep_keys: Set[str] = set()
    for feat_name, entries in raw_features.items():
        if not isinstance(feat_name, str) or not isinstance(entries, list):
            continue
        cleaned = [item for item in entries if isinstance(item, str) and item]
        features_table[feat_name] = cleaned
        for item in cleaned:
            if item.startswith("dep:"):
                explicit_dep_keys.add(item[4:])
    return features_table, explicit_dep_keys


def _expand_crate_features(
    features_table: Dict[str, List[str]],
    optional_dep_keys: Set[str],
    explicit_dep_keys: Set[str],
    active_feats: Set[str],
    active_opt_deps: Set[str],
    strong_dep_feats: Dict[str, Set[str]],
    weak_dep_feats: Dict[str, Set[str]],
) -> bool:
    changed = False
    for feat in list(active_feats):
        entries = features_table.get(feat)
        if entries is None:
            if feat in optional_dep_keys and feat not in explicit_dep_keys and feat not in active_opt_deps:
                active_opt_deps.add(feat)
                changed = True
            continue
        for item in entries:
            if item.startswith("dep:"):
                dk = item[4:]
                if dk not in active_opt_deps:
                    active_opt_deps.add(dk)
                    changed = True
            elif "?/" in item:
                dk, sub = item.split("?/", 1)
                bucket = weak_dep_feats.setdefault(dk, set())
                if sub not in bucket:
                    bucket.add(sub)
                    changed = True
            elif "/" in item:
                dk, sub = item.split("/", 1)
                if dk not in active_opt_deps:
                    active_opt_deps.add(dk)
                    changed = True
                bucket = strong_dep_feats.setdefault(dk, set())
                if sub not in bucket:
                    bucket.add(sub)
                    changed = True
            elif item in features_table:
                if item not in active_feats:
                    active_feats.add(item)
                    changed = True
            elif item in optional_dep_keys and item not in explicit_dep_keys:
                if item not in active_opt_deps:
                    active_opt_deps.add(item)
                    changed = True
    return changed


def _resolve_android_workspace_deps(
    crate_manifests: Dict[str, tuple[Dict[str, Any], str]],
    ws_deps: Dict[str, Any],
    *,
    root_crate: str = ANDROID_ROOT_CRATE,
    root_features: tuple[str, ...] = ANDROID_ROOT_FEATURES,
) -> Dict[str, List[str]]:
    crate_names = set(crate_manifests.keys())
    android_edges: Dict[str, List[_WorkspaceDepEdge]] = {}
    features_tables: Dict[str, Dict[str, List[str]]] = {}
    explicit_dep_keys: Dict[str, Set[str]] = {}
    optional_dep_keys: Dict[str, Set[str]] = {}

    for cname, (manifest_data, _) in crate_manifests.items():
        edges = _extract_workspace_dep_edges(manifest_data, ws_deps, crate_names, android_only=True)
        android_edges[cname] = edges
        ftable, explicit_keys = _parse_manifest_features(manifest_data)
        features_tables[cname] = ftable
        explicit_dep_keys[cname] = explicit_keys
        optional_dep_keys[cname] = {edge.dep_key for edge in edges if edge.optional}

    reachable: Set[str] = set()
    active_feats: Dict[str, Set[str]] = {cname: set() for cname in crate_names}
    active_opt_deps: Dict[str, Set[str]] = {cname: set() for cname in crate_names}
    strong_dep_feats: Dict[str, Dict[str, Set[str]]] = {cname: {} for cname in crate_names}
    weak_dep_feats: Dict[str, Dict[str, Set[str]]] = {cname: {} for cname in crate_names}

    if root_crate in crate_names:
        reachable.add(root_crate)
        if "default" in features_tables[root_crate]:
            active_feats[root_crate].add("default")
        active_feats[root_crate].update(root_features)

    changed = True
    while changed:
        changed = False
        for cname in list(reachable):
            if _expand_crate_features(
                features_tables[cname],
                optional_dep_keys[cname],
                explicit_dep_keys[cname],
                active_feats[cname],
                active_opt_deps[cname],
                strong_dep_feats[cname],
                weak_dep_feats[cname],
            ):
                changed = True
            for edge in android_edges[cname]:
                if edge.optional and edge.dep_key not in active_opt_deps[cname]:
                    continue
                target = edge.target_crate
                if target not in reachable:
                    reachable.add(target)
                    changed = True
                target_feats = active_feats[target]
                if (
                    edge.default_features
                    and "default" in features_tables[target]
                    and "default" not in target_feats
                ):
                    target_feats.add("default")
                    changed = True
                for feat in edge.features:
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True
                for feat in strong_dep_feats[cname].get(edge.dep_key, ()):
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True
                for feat in weak_dep_feats[cname].get(edge.dep_key, ()):
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True

    return {
        cname: (
            sorted(
                {
                    edge.target_crate
                    for edge in android_edges[cname]
                    if not edge.optional or edge.dep_key in active_opt_deps[cname]
                }
            )
            if cname in reachable
            else []
        )
        for cname in crate_names
    }


def discover_workspace_crates(repo_root: pathlib.Path) -> Dict[str, Dict[str, Any]]:
    """Derive crate membership and workspace dependency edges from `Cargo.toml` manifests.

    Falls back to `DEFAULT_RUST_CRATES` when manifests are absent or unparseable.
    """
    if tomllib is None:
        return DEFAULT_RUST_CRATES
    root_manifest = repo_root / "Cargo.toml"
    try:
        root_data = tomllib.loads(root_manifest.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError, ValueError):
        return DEFAULT_RUST_CRATES

    workspace = root_data.get("workspace")
    if not isinstance(workspace, dict):
        return DEFAULT_RUST_CRATES
    raw_members = workspace.get("members")
    if not isinstance(raw_members, list):
        return DEFAULT_RUST_CRATES

    resolved_root = repo_root.resolve()
    raw_exclude = workspace.get("exclude")
    excluded_dirs = (
        {p.resolve() for p in _expand_member_patterns(repo_root, raw_exclude)}
        if isinstance(raw_exclude, list)
        else set()
    )
    ws_deps = workspace.get("dependencies")
    ws_deps_table = ws_deps if isinstance(ws_deps, dict) else {}

    crate_manifests: Dict[str, tuple[Dict[str, Any], str]] = {}
    for member_dir in _expand_member_patterns(repo_root, raw_members):
        resolved_member = member_dir.resolve()
        if resolved_member in excluded_dirs:
            continue
        manifest_path = member_dir / "Cargo.toml"
        if not manifest_path.is_file():
            continue
        try:
            member_data = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
            rel_dir = resolved_member.relative_to(resolved_root).as_posix().rstrip("/")
        except (OSError, tomllib.TOMLDecodeError, ValueError):
            return DEFAULT_RUST_CRATES
        if rel_dir in ("", "."):
            continue
        pkg = member_data.get("package")
        pkg_name = pkg.get("name") if isinstance(pkg, dict) else None
        if isinstance(pkg_name, str) and pkg_name:
            crate_manifests[pkg_name] = (member_data, rel_dir)

    if not crate_manifests:
        return DEFAULT_RUST_CRATES

    crate_names = set(crate_manifests.keys())
    android_workspace_deps = _resolve_android_workspace_deps(crate_manifests, ws_deps_table)
    return {
        name: {
            "rel_dir": rel_dir,
            "workspace_deps": _extract_workspace_deps(member_data, ws_deps_table, crate_names),
            "android_workspace_deps": android_workspace_deps[name],
        }
        for name, (member_data, rel_dir) in sorted(crate_manifests.items())
    }


def build_reverse_crate_graph(
    rust_crates: Dict[str, Dict[str, Any]],
    *,
    dep_key: str = "workspace_deps",
) -> Dict[str, Set[str]]:
    rev: Dict[str, Set[str]] = {c: set() for c in rust_crates}
    for cname, cinfo in rust_crates.items():
        deps = cinfo.get(dep_key)
        if deps is None:
            deps = cinfo.get("workspace_deps", [])
        for dep in deps:
            if dep in rev:
                rev[dep].add(cname)
    return rev


def transitive_reverse_crates(start: Set[str], rev: Dict[str, Set[str]]) -> Set[str]:
    closure = set(start)
    q = collections.deque(start)
    while q:
        curr = q.popleft()
        for rdep in rev.get(curr, set()):
            if rdep not in closure:
                closure.add(rdep)
                q.append(rdep)
    return closure


def _resolve_android_and_desktop_crates(
    crates_graph: Dict[str, Dict[str, Any]],
) -> tuple[Set[str], Set[str]]:
    android_crates = set(ANDROID_PERF_CARGO_CRATES)
    if ANDROID_ROOT_CRATE in crates_graph:
        queue = collections.deque([ANDROID_ROOT_CRATE])
        android_crates.add(ANDROID_ROOT_CRATE)
        while queue:
            curr = queue.popleft()
            cinfo = crates_graph.get(curr, {})
            deps = cinfo.get("android_workspace_deps")
            if deps is None:
                deps = cinfo.get("workspace_deps", [])
            for dep in deps:
                if dep not in android_crates:
                    android_crates.add(dep)
                    queue.append(dep)
    desktop_only_crates = set(crates_graph.keys()) - android_crates
    return android_crates, desktop_only_crates
