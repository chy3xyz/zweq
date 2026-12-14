#!/usr/bin/env python3
"""依赖 pin 体检：tag 是否还在、master pin 是否已经可以被 tag 替换。

背景：本仓的依赖一律按「tag + 提交 SHA」钉死（可复现构建），但 zmodu 这类
「release commit 已进 master、tag 还没推」的窗口期只能先 pin 分支提交。一旦上游
补了 tag，就应该换回 tag pin——否则 `?ref=master#sha` 会一直跟着一个分支名走，
`zig fetch` 的 hash 也无法对照 tag 复现。

做三件事：
  1. tag pin：确认该 tag 仍指向声明的 SHA（tag 被挪动/重打会在这里暴露）；
  2. 分支 pin：看这个提交现在有没有 tag；有就提示换回 tag；
  3. 报告每个仓库的最新 tag，方便判断「要不要升」。

用法：
  python3 scripts/check_deps_pins.py            # 有漂移返回 1
  python3 scripts/check_deps_pins.py --offline  # 只做静态检查（不联网）

网络失败按 WARN 处理（不判失败），只有「tag 不存在 / SHA 不一致」才返回 1——
那是可复现构建被破坏，和网络无关。
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ZONS = ["build.zig.zon", "zweq-cloud/build.zig.zon"]

DEP_RE = re.compile(
    r'\.url = "(?P<url>[^"]+)",\s*\n\s*\.hash = "(?P<hash>[^"]+)"'
)
GIT_URL_RE = re.compile(r"^git\+(?P<repo>https://[^?]+)\?ref=(?P<ref>[^#]+)(?:#(?P<sha>[0-9a-f]{7,40}))?$")
TAG_LIKE = re.compile(r"^v?\d+\.\d+")


def parse_zon(path: Path) -> list[dict]:
    text = path.read_text()
    out = []
    for m in DEP_RE.finditer(text):
        url = m.group("url")
        gm = GIT_URL_RE.match(url)
        out.append({
            "zon": str(path.relative_to(ROOT)),
            "url": url,
            "hash": m.group("hash"),
            "repo": gm.group("repo") if gm else None,
            "ref": gm.group("ref") if gm else None,
            "sha": (gm.group("sha") or "") if gm else "",
        })
    return out


def ls_remote_tags(repo: str) -> dict[str, str] | None:
    """tag → 提交 SHA（优先 peeled `^{}`，即 tag 指向的真实提交）。"""
    try:
        res = subprocess.run(["git", "ls-remote", "--tags", repo],
                             capture_output=True, text=True, timeout=90)
    except Exception as exc:
        print(f"  WARN: ls-remote {repo} 失败：{exc}")
        return None
    if res.returncode != 0:
        print(f"  WARN: ls-remote {repo} 返回 {res.returncode}")
        return None
    tags: dict[str, str] = {}
    peeled: dict[str, str] = {}
    for line in res.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or not parts[1].startswith("refs/tags/"):
            continue
        sha, name = parts[0], parts[1][len("refs/tags/"):]
        if name.endswith("^{}"):
            peeled[name[:-3]] = sha
        else:
            tags[name] = sha
    tags.update(peeled)
    return tags


def version_key(tag: str):
    """只认语义化 tag（v1.2.3 / 1.2.3）；snap-2026-10-16 这类返回 None。"""
    m = re.match(r"^v?(\d+(?:\.\d+)*)$", tag)
    if not m:
        return None
    return tuple(int(x) for x in m.group(1).split("."))


def latest_version_tag(tags: dict) -> str:
    versioned = [t for t in tags if version_key(t)]
    return max(versioned, key=version_key) if versioned else "(no version tags)"


def main() -> int:
    ap = argparse.ArgumentParser(description="依赖 pin 体检")
    ap.add_argument("--offline", action="store_true", help="不访问远端（只静态检查）")
    args = ap.parse_args()

    deps: list[dict] = []
    for z in ZONS:
        p = ROOT / z
        if p.exists():
            deps.extend(parse_zon(p))
    if not deps:
        print("FAIL: 没解析到任何依赖（build.zig.zon 格式变了？）")
        return 1

    print(f"deps: {len(deps)} 条，来自 {len(set(d['zon'] for d in deps))} 个 manifest")
    if args.offline:
        for d in deps:
            print(f"  {Path(d['repo'] or d['url']).name}: ref={d['ref']} sha={d['sha'][:9]}")
        return 0

    cache: dict[str, dict[str, str] | None] = {}
    problems: list[str] = []
    for d in deps:
        if not d["repo"] or not d["ref"]:
            print(f"  SKIP {d['url']}（非 git+…?ref= 形式）")
            continue
        if d["repo"] not in cache:
            cache[d["repo"]] = ls_remote_tags(d["repo"])
        tags = cache[d["repo"]]
        name = d["repo"].rsplit("/", 1)[-1]
        if tags is None:
            print(f"  SKIP {name}（远端不可达）")
            continue
        latest = latest_version_tag(tags)
        if TAG_LIKE.match(d["ref"]):
            actual = tags.get(d["ref"])
            if actual is None:
                print(f"  FAIL {name}: tag {d['ref']} 在远端不存在")
                problems.append(f"{name}: tag {d['ref']} 不存在")
            elif d["sha"] and not actual.startswith(d["sha"][:7]) and not d["sha"].startswith(actual[:7]):
                print(f"  FAIL {name}: tag {d['ref']} 现在指向 {actual[:9]}，声明的是 {d['sha'][:9]}")
                problems.append(f"{name}: tag {d['ref']} 被挪动（{d['sha'][:9]} → {actual[:9]}）")
            else:
                print(f"  OK   {name}: {d['ref']} = {d['sha'][:9]}（最新 tag {latest}）")
        else:
            # 分支 pin：看这个提交是否已经有 tag 了。
            same = [t for t, s in tags.items() if d["sha"] and s.startswith(d["sha"][:12]) and version_key(t)]
            if same:
                best = max(same, key=version_key)
                print(f"  TODO {name}: {d['ref']}@{d['sha'][:9]} 已可用 tag {best} 替代"
                      f" → 改 ?ref={best}#{d['sha'][:9]} 并 zig fetch 更新 hash")
            else:
                print(f"  PIN  {name}: {d['ref']}@{d['sha'][:9]} 暂无对应 tag（最新 tag {latest}）")

    if problems:
        print("FAIL: 依赖 pin 与远端不一致（可复现构建被破坏）：")
        for p in problems:
            print("  - " + p)
        return 1
    print("OK: 依赖 pin 与远端一致")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
