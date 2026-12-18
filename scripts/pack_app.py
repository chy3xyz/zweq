#!/usr/bin/env python3
"""打包 apps/<slug>/ → 可上传的 App zip（POST /api/v1/apps/install 的 body）。

用法:
    python3 scripts/pack_app.py apps/hello
    python3 scripts/pack_app.py apps/hello --app-dir /opt/zweq/uploads/apps-install/hello
    python3 scripts/pack_app.py apps/hello --out dist/apps

做了：
  - 校验 manifest.json（slug/name/version、modules[] 结构、顶层混写等）
  - 把 manifest 里 {{APP_DIR}} 替换成 --app-dir（宿主 install dir，即 server.cmd 的绝对路径前缀）
  - 排除 .git / __pycache__ / node_modules / .venv / .appignore 列出的路径
  - 输出 zip（manifest.json 在根）: <out>/<slug>-<version>.zip
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

SLUG_RE = re.compile(r"^[a-z0-9_-]{1,64}$")
MODULE_RE = re.compile(r"^[a-z][a-z0-9_-]{0,31}$")
SKIP_DIRS = {".git", "__pycache__", ".venv", "node_modules", ".pytest_cache", ".mypy_cache"}
SKIP_FILES = {".DS_Store", ".appignore"}


def load_ignore(app_dir: Path) -> list[str]:
    p = app_dir / ".appignore"
    if not p.exists():
        return []
    return [ln.strip() for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip() and not ln.startswith("#")]


def ignored(rel: str, patterns: list[str]) -> bool:
    parts = rel.split("/")
    if any(part in SKIP_DIRS for part in parts):
        return True
    if parts[-1] in SKIP_FILES:
        return True
    for pat in patterns:
        if rel == pat or rel.startswith(pat.rstrip("/") + "/") or fnmatch.fnmatch(rel, pat):
            return True
    return False


def validate(m: dict, app_dir: Path) -> list[str]:
    errs: list[str] = []
    slug = m.get("slug")
    if not (isinstance(slug, str) and SLUG_RE.match(slug)):
        errs.append("slug 缺失或非法（^[a-z0-9_-]{1,64}$）")
    elif slug != app_dir.name:
        errs.append(f"目录名 {app_dir.name!r} != manifest.slug {slug!r}")
    if not str(m.get("name", "")).strip():
        errs.append("name 必填")
    if not str(m.get("version", "")).strip():
        errs.append("version 必填（缺省 1.0.0 由宿主补，但包里建议写明）")
    if not (isinstance(m.get("base_url"), str) and m["base_url"].startswith(("http://", "https://"))):
        errs.append("base_url 必填（http:// 或 https://）")
    srv = m.get("server") or {}
    if not isinstance(srv, dict) or not str(srv.get("cmd", "")).strip():
        errs.append("server.cmd 必填")
    mods = m.get("modules") or []
    if mods:
        if any(m.get(k) for k in ("menus", "settings", "events", "permissions")):
            errs.append("顶层 menus/settings/events/permissions 与 modules[] 只能二选一")
        seen = set()
        for i, mod in enumerate(mods):
            nm = mod.get("name", "")
            if not (isinstance(nm, str) and MODULE_RE.match(nm)):
                errs.append(f"modules[{i}].name 非法: {nm!r}")
            if nm in seen:
                errs.append(f"modules[{i}].name 重复: {nm}")
            seen.add(nm)
            if not str(mod.get("title", "")).strip():
                errs.append(f"modules[{i}].title 必填")
            for a in mod.get("permissions", []):
                if not isinstance(a, str) or not a or ":" in a:
                    errs.append(f"modules[{i}].permissions 应为动作名（不含 ':'）: {a!r}")
        for mod in mods:
            for dep in mod.get("depends_on", []):
                if dep not in seen:
                    errs.append(f"modules[{mod.get('name')}].depends_on 引用未声明 module: {dep}")
    return errs


def main() -> int:
    ap = argparse.ArgumentParser(description="打包 apps/<slug>/ → 可上传的 App zip")
    ap.add_argument("app_dir", help="例如 apps/hello")
    ap.add_argument("--out", default="dist/apps", help="输出目录（默认 dist/apps）")
    ap.add_argument("--app-dir", dest="installed_dir", default="",
                    help="安装目录（替换 manifest 里的 {{APP_DIR}}，即 server.cmd 的路径）")
    args = ap.parse_args()

    app_dir = Path(args.app_dir)
    mf = app_dir / "manifest.json"
    if not mf.exists():
        print(f"找不到 {mf}", file=sys.stderr)
        return 1
    raw = mf.read_text(encoding="utf-8")
    try:
        m = json.loads(raw)
    except json.JSONDecodeError as exc:
        print(f"manifest.json 不是合法 JSON: {exc}", file=sys.stderr)
        return 1
    errs = validate(m, app_dir)
    if errs:
        print("manifest 校验失败：", file=sys.stderr)
        for e in errs:
            print("  -", e, file=sys.stderr)
        return 1

    if "{{APP_DIR}}" in raw:
        if args.installed_dir:
            raw = raw.replace("{{APP_DIR}}", args.installed_dir.rstrip("/"))
        else:
            print("警告：manifest 里仍含 {{APP_DIR}} —— 安装后 server.cmd 不会启动；"
                  "请传 --app-dir <宿主 install dir> 再打一次", file=sys.stderr)

    slug = m["slug"]
    version = str(m.get("version", "1.0.0"))
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    out_zip = out_dir / f"{slug}-{version}.zip"

    patterns = load_ignore(app_dir)
    files: list[Path] = []
    for root, dirs, names in __import__("os").walk(app_dir):
        dirs[:] = [d for d in dirs if not ignored(str((Path(root) / d).relative_to(app_dir)) + "/", patterns)]
        for n in names:
            rel = str((Path(root) / n).relative_to(app_dir))
            if ignored(rel, patterns):
                continue
            if rel == "manifest.json":
                continue
            files.append(Path(root) / n)
    files.sort()

    with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("manifest.json", raw)
        for f in files:
            rel = str(f.relative_to(app_dir))
            st = f.stat()
            zi = zipfile.ZipInfo(rel)
            zi.external_attr = (st.st_mode & 0xFFFF) << 16
            z.writestr(zi, f.read_bytes())

    digest = hashlib.sha256(out_zip.read_bytes()).hexdigest()[:16]
    print(f"{out_zip}  ({len(files) + 1} 个文件, sha256:{digest})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
