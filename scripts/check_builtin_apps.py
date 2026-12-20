#!/usr/bin/env python3
"""builtin App 不变量：builtin registry ↔ 宿主 route catalog。

check_builtin_apps.py —— Caddy 式 builtin App 的维护闸：
  - 一个 App 一个描述符文件 src/modules/apps/builtin/<slug>.zig（types.zig 除外）
  - slug == 文件名；slug 唯一；host_module 唯一
  - 每个 host_module 都必须在宿主路由目录里存在：api.zig 的 `.module = "x"` 字面量
    或 module_name 常量（单模块 App 的默认）
  - 反向：api.zig 里写的 `.module = "x"` 字面量必须属于某个 builtin App（core 白名单为空）
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BDIR = ROOT / 'src' / 'modules' / 'apps' / 'builtin'


def parse_descriptors():
    apps = {}
    for f in sorted(BDIR.glob('*.zig')):
        if f.name == 'types.zig':
            continue
        text = f.read_text(encoding='utf-8')
        m_slug = re.search(r'\.slug\s*=\s*"([^"]+)"', text)
        if not m_slug:
            raise SystemExit(f'{f}: missing .slug')
        slug = m_slug.group(1)
        host_mods = re.findall(r'\.host_module\s*=\s*"([^"]+)"', text)
        mod_names = re.findall(r'\.name\s*=\s*"([^"]+)"', text)
        apps[slug] = (f, host_mods, mod_names)
    return apps


def route_catalog():
    literal_modules = set()
    named_modules = set()
    for f in sorted((ROOT / 'src' / 'modules').glob('*/api.zig')):
        t = f.read_text(encoding='utf-8')
        literal_modules.update(re.findall(r'\.module\s*=\s*"([^"]+)"', t))
        named_modules.update(re.findall(r'\bmodule_name\s*=\s*"([^"]+)"', t))
    return literal_modules, named_modules


def main() -> int:
    apps = parse_descriptors()
    literal_modules, named_modules = route_catalog()
    errors = []

    if len(apps) != 10:
        errors.append(f'expected 10 builtin apps, got {len(apps)}: {sorted(apps)}')

    seen_host = {}
    for slug, (f, host_mods, mod_names) in apps.items():
        if f.stem != slug:
            errors.append(f'{f.name}: file stem != slug {slug!r}')
        if not host_mods:
            errors.append(f'{slug}: no host_module')
        if len(host_mods) != len(set(host_mods)):
            errors.append(f'{slug}: duplicate host_module')
        for hm in host_mods:
            if hm in seen_host:
                errors.append(f'host_module {hm!r} belongs to both {seen_host[hm]!r} and {slug!r}')
            seen_host[hm] = slug
            if hm not in literal_modules and hm not in named_modules:
                errors.append(f'{slug}: host_module {hm!r} not found in any api.zig route catalog')

    # 反向：api.zig 的 .module 字面量必须是某个 builtin app 的 host_module（core 白名单为空）。
    for lm in sorted(literal_modules):
        if lm not in seen_host:
            errors.append(f'api.zig .module={lm!r} does not belong to any builtin app (host_module)')

    if errors:
        print('BUILTIN APPS FAILED:')
        for e in errors:
            print('  -', e)
        return 1
    print('OK: %d builtin apps, %d host_modules all covered by route catalog (literal=%d, module_name=%d)' % (len(apps), len(seen_host), len(literal_modules), len(named_modules)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
