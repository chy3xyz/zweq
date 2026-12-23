#!/usr/bin/env python3
"""旧扁平化前路径回归闸：活跃文档/脚本里不得再出现旧布局路径。

check_docs_paths.py —— 上一轮把共享编排文件从 src/wiring/、src/nav/、
src/apps/{core,registry}.zig 等扁平化到 src/ 顶层（src/wiring_*.zig、
src/nav_*.zig、src/apps_core.zig、src/apps_registry.zig），这里只扫描活跃
文件，防止旧路径在文档/脚手架里回潮。

有意保留历史路径的历史记录型文档（docs/MODULITH.md、docs/APP_PLATFORM.md、
CHANGELOG.md）不在扫描范围内。

旧串均为显式目录/文件名（带斜杠或 .zig 后缀），不会误判新路径：
src/wiring_services.zig、src/apps_registry.zig、src/nav_catalog.zig、
src/apps_shared_auth.zig 等。
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

# 活跃文件（存在才扫）；.agents/skills/**/*.md 用 glob 展开。
ACTIVE_FILES = [
    'docs/NEW_APP.md',
    'docs/START_NEW_PROJECT.md',
    'docs/DIRECTORY.md',
    'docs/ARCHITECTURE.md',
    'scripts/new_app.py',
    'src/apps/README.md',
    'README.md',
    'README.zh-CN.md',
]
ACTIVE_GLOBS = [
    '.agents/skills/**/*.md',
]

# 旧布局路径：明确匹配旧串，避开新扁平化文件名。
OLD_PATH_PATTERNS = [
    (r'(?<![A-Za-z0-9_])src/wiring/', 'src/wiring/*'),
    (r'(?<![A-Za-z0-9_])src/middleware/', 'src/middleware/*'),
    (r'(?<![A-Za-z0-9_])src/services/', 'src/services/*'),
    (r'(?<![A-Za-z0-9_])src/nav/', 'src/nav/*'),
    (r'(?<![A-Za-z0-9_])src/apps/registry\.zig', 'src/apps/registry.zig'),
    (r'(?<![A-Za-z0-9_])src/apps/core\.zig', 'src/apps/core.zig'),
    (r'(?<![A-Za-z0-9_])src/apps/shared/', 'src/apps/shared/*'),
    (r'(?<![A-Za-z0-9_])src/apps/shop/shared/', 'src/apps/shop/shared/*'),
    (r'(?<![A-Za-z0-9_])wiring/(services|http|scheduled|static)\.zig', 'wiring/*.zig'),
    (r'(?<![A-Za-z0-9_])apps/registry\.zig', 'apps/registry.zig'),
    (r'(?<![A-Za-z0-9_])apps/core\.zig', 'apps/core.zig'),
    (r'(?<![A-Za-z0-9_])nav/(catalog|admin)\.zig', 'nav/*.zig'),
    (r'(?<![A-Za-z0-9_])apps/shared/api_auth\.zig', 'apps/shared/api_auth.zig'),
]
COMPILED = [(re.compile(p), label) for p, label in OLD_PATH_PATTERNS]


def active_files():
    files = []
    seen = set()
    for rel in ACTIVE_FILES:
        f = ROOT / rel
        if f.is_file() and f not in seen:
            seen.add(f)
            files.append(f)
    for pattern in ACTIVE_GLOBS:
        for f in sorted(ROOT.glob(pattern)):
            if f.is_file() and f not in seen:
                seen.add(f)
                files.append(f)
    return files


def main():
    files = active_files()
    hits = []
    for f in files:
        rel = f.relative_to(ROOT)
        try:
            lines = f.read_text(encoding='utf-8').splitlines()
        except UnicodeDecodeError:
            continue
        for lineno, line in enumerate(lines, 1):
            for regex, label in COMPILED:
                if regex.search(line):
                    hits.append((str(rel), lineno, label, line.strip()))
                    break  # 一行只报首个命中的旧路径模式，避免重叠模式重复列出

    if hits:
        print(f'FAILED: old pre-flattening path(s) found in active docs/scripts ({len(hits)} hit(s)):')
        for path, lineno, label, line in hits:
            print(f'  {path}:{lineno}: [{label}] {line}')
        return 1

    print(f'OK: docs paths check passed ({len(files)} active file(s) scanned, no old paths)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
