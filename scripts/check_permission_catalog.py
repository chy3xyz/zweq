#!/usr/bin/env python3
"""权限码目录一致性闸：catalog ↔ src/**/*.zig 里的 permission 字面量。

check_permission_catalog.py —— 防止 RBAC 权限码漂移：
  1. src/modules/permission/catalog/catalog.zig 的 entries 里不得有重复权限码
  2. src/**/*.zig 里所有 `permission = "..."` 字面量（路由 meta、导航目录等）
     必须存在于 catalog
  3. catalog 中暂未被代码引用的权限码只打印提示、不失败（当前 apps:use 是预期
     额外项，见 middleware_app_proxy.zig 的 permissionMatches）
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = ROOT / 'src' / 'modules' / 'permission' / 'catalog' / 'catalog.zig'

ENTRY_RE = re.compile(r'\.\{([^{}]*)\}')
MODULE_RE = re.compile(r'\.module\s*=\s*"([^"]+)"')
ACTION_RE = re.compile(r'\.action\s*=\s*"([^"]+)"')
USAGE_RE = re.compile(r'(?<![A-Za-z0-9_])permission\s*=\s*"([^"]*)"')


def strip_comments(text):
    """去掉 // 行注释与 /* */ 块注释（保留换行以维持行号），同时跳过字符串字面量。"""
    out = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == '"':
            out.append(c)
            i += 1
            while i < n:
                ch = text[i]
                out.append(ch)
                i += 1
                if ch == '\\' and i < n:
                    out.append(text[i])
                    i += 1
                elif ch == '"':
                    break
        elif c == '/' and i + 1 < n and text[i + 1] == '/':
            while i < n and text[i] != '\n':
                i += 1
        elif c == '/' and i + 1 < n and text[i + 1] == '*':
            i += 2
            while i + 1 < n and not (text[i] == '*' and text[i + 1] == '/'):
                if text[i] == '\n':
                    out.append('\n')
                i += 1
            i = min(i + 2, n)
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def parse_catalog():
    """解析 catalog.zig 的 entries → {code: 出现次数}。"""
    text = CATALOG.read_text(encoding='utf-8')
    text = strip_comments(text)
    m = re.search(r'const\s+entries\s*=\s*\[_\]Entry\s*\{(.*?)\n\};', text, re.S)
    body = m.group(1) if m else text
    counts = {}
    for block in ENTRY_RE.findall(body):
        mm = MODULE_RE.search(block)
        am = ACTION_RE.search(block)
        if not mm or not am:
            continue
        code = f'{mm.group(1)}:{am.group(1)}'
        counts[code] = counts.get(code, 0) + 1
    return counts


def scan_usages():
    """扫描 src/**/*.zig 的 permission 字面量 → {code: [(relpath, line), ...]}。"""
    usages = {}
    for f in sorted((ROOT / 'src').rglob('*.zig')):
        if f == CATALOG:
            continue
        text = strip_comments(f.read_text(encoding='utf-8'))
        for m in USAGE_RE.finditer(text):
            code = m.group(1)
            line = text.count('\n', 0, m.start()) + 1
            usages.setdefault(code, []).append((str(f.relative_to(ROOT)), line))
    return usages


def main():
    if not CATALOG.is_file():
        print(f'FAIL: catalog not found: {CATALOG}')
        return 1

    catalog = parse_catalog()
    if not catalog:
        print(f'FAIL: no entries parsed from {CATALOG.relative_to(ROOT)}')
        return 1

    usages = scan_usages()
    failures = []

    duplicates = sorted(code for code, n in catalog.items() if n > 1)
    for code in duplicates:
        failures.append(f'duplicate catalog code: {code} ({catalog[code]}x in catalog.zig)')

    for code in sorted(usages):
        if code not in catalog:
            for path, line in usages[code]:
                failures.append(f'unknown permission code: {code} at {path}:{line}')

    unused = sorted(code for code in catalog if code not in usages)
    if unused:
        print(f'NOTE: {len(unused)} catalog code(s) not referenced in src/**/*.zig: ' + ', '.join(unused))

    if failures:
        print(f'FAILED: permission catalog check ({len(failures)} problem(s)):')
        for f in failures:
            print(f'  - {f}')
        return 1

    print(
        f'OK: permission catalog check passed '
        f'({len(catalog)} catalog codes, {len(usages)} referenced codes, {len(unused)} unused)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
