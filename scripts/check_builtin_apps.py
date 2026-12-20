#!/usr/bin/env python3
"""builtin App 不变量：builtin registry ↔ 宿主 route catalog。

check_builtin_apps.py —— Caddy 式 builtin App 的维护闸：
  - 一个 App 一个描述符文件 src/apps/<slug>/app.zig（描述符与 App 模块代码同目录）
  - 每个 src/apps/<slug>/ 目录（shared/ 除外）都必须有 app.zig + module.zig
  - slug == 目录名；slug 唯一；host_module 唯一
  - 每个 host_module 都必须在宿主路由目录里存在：api.zig 的 `.module = "x"` 字面量
    或 module_name 常量（单模块 App 的默认）
  - 反向：api.zig 里写的 `.module = "x"` 字面量必须属于某个 builtin App（core 白名单为空）
  - scripts/new_app.py 生成的草稿（目录里有 .scaffold）跳过早些的不变量与 10 个计数：
    接线完成、删掉 .scaffold 后才重新纳入。
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
APPS = ROOT / 'src' / 'apps'

# scripts/new_app.py 的草稿标记（也是其 DRAFT_MARKER）。
DRAFT_MARKER = '.scaffold'
# src/apps/ 下不是 App 目录的目录：core 门面小件。
NON_APP_DIRS = {'shared'}


def app_dirs():
    """src/apps/*/ 里的 App 目录（shared/ 是 core 门面小件，不是 App）。"""
    return sorted(p for p in APPS.iterdir() if p.is_dir() and p.name not in NON_APP_DIRS)


def is_draft(app_dir):
    """new_app.py 生成的草稿：有 .scaffold 标记，接线前不参与不变量。"""
    return (app_dir / DRAFT_MARKER).exists()


def parse_descriptors(dirs):
    apps = {}
    for d in dirs:
        f = d / 'app.zig'
        if not f.is_file():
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
    api_files = sorted((ROOT / 'src' / 'modules').glob('*/api.zig')) + sorted(
        p for p in APPS.glob('*/api.zig') if not is_draft(p.parent)
    )
    for f in api_files:
        t = f.read_text(encoding='utf-8')
        literal_modules.update(re.findall(r'\.module\s*=\s*"([^"]+)"', t))
        named_modules.update(re.findall(r'\bmodule_name\s*=\s*"([^"]+)"', t))
    return literal_modules, named_modules


def main() -> int:
    dirs = app_dirs()
    errors = []
    for d in dirs:
        for name in ('app.zig', 'module.zig'):
            if not (d / name).is_file():
                errors.append('%s: missing %s (every src/apps/<slug>/ needs app.zig + module.zig)'
                              % (d.relative_to(ROOT), name))

    drafts = [d for d in dirs if is_draft(d)]
    live = [d for d in dirs if not is_draft(d)]
    apps = parse_descriptors(live)
    literal_modules, named_modules = route_catalog()

    if len(apps) != 10:
        errors.append(f'expected 10 builtin apps, got {len(apps)}: {sorted(apps)}')

    seen_host = {}
    for slug, (f, host_mods, mod_names) in apps.items():
        if f.parent.name != slug:
            errors.append(f'{f}: directory != slug {slug!r}')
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
    suffix = ''
    if drafts:
        suffix = ' [drafts skipped (delete .scaffold after wiring): %s]' % ', '.join(d.name for d in drafts)
    print('OK: %d builtin apps, %d host_modules all covered by route catalog (literal=%d, module_name=%d)%s' % (len(apps), len(seen_host), len(literal_modules), len(named_modules), suffix))
    return 0


if __name__ == '__main__':
    sys.exit(main())
