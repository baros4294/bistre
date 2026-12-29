"""Shared path constants and workspace helpers for `.github/scripts/` unit tests."""

from __future__ import annotations

import pathlib
import sys
import tomllib

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

NO_FLAGS = {
    "touches_lockfile": False,
    "touches_ffi_abi": False,
    "touches_public_api": False,
    "touches_android_cfg": False,
}


def default_linux_workspace_deps(root_crate: str) -> set[str]:
    root_toml = tomllib.loads((REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8"))
    ws = root_toml["workspace"]
    ws_deps = ws.get("dependencies", {})
    manifests: dict[str, tuple[str, dict]] = {}
    for member in ws["members"]:
        manifest_path = REPO_ROOT / member / "Cargo.toml"
        data = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
        manifests[data["package"]["name"]] = (member.rstrip("/"), data)

    def linux_dep_tables(data: dict) -> list[dict]:
        tables = []
        for section in ("dependencies", "build-dependencies"):
            tbl = data.get(section)
            if isinstance(tbl, dict):
                tables.append(tbl)
        for cfg_expr, cfg_tbl in data.get("target", {}).items():
            if not isinstance(cfg_tbl, dict):
                continue
            is_linux = (
                "linux" in cfg_expr
                or "unix" in cfg_expr
                or not any(
                    non_linux in cfg_expr
                    for non_linux in ("windows", "android", "macos", "ios")
                )
            )
            if not is_linux:
                continue
            for section in ("dependencies", "build-dependencies"):
                tbl = cfg_tbl.get(section)
                if isinstance(tbl, dict):
                    tables.append(tbl)
        return tables

    def enabled_default_features(data: dict) -> set[str]:
        features = data.get("features", {})
        enabled: set[str] = set()
        stack = list(features.get("default", []))
        while stack:
            feat = stack.pop()
            if feat in enabled:
                continue
            enabled.add(feat)
            if feat.startswith("dep:"):
                enabled.add(feat[4:])
            elif "/" in feat:
                enabled.add(feat.split("/", 1)[0].rstrip("?"))
            for nested in features.get(feat, []):
                stack.append(nested)
        return enabled

    visited: set[str] = set()
    stack = [root_crate]
    while stack:
        crate = stack.pop()
        if crate in visited or crate not in manifests:
            continue
        visited.add(crate)
        _, data = manifests[crate]
        default_feats = enabled_default_features(data)
        for tbl in linux_dep_tables(data):
            for dep_key, dep_spec in tbl.items():
                if not isinstance(dep_spec, dict):
                    continue
                if dep_spec.get("optional") is True and dep_key not in default_feats:
                    continue
                dep_name = None
                if "path" in dep_spec:
                    dep_name = dep_spec.get("package", dep_key)
                elif dep_spec.get("workspace") is True:
                    ws_spec = ws_deps.get(dep_key)
                    if isinstance(ws_spec, dict) and "path" in ws_spec:
                        dep_name = ws_spec.get("package", dep_key)
                if dep_name in manifests:
                    stack.append(dep_name)
    return {f"{manifests[name][0]}/**" for name in visited}
