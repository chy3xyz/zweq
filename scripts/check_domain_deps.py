#!/usr/bin/env python3
"""Modulith 子域边界 lint —— src/apps/<app>/domains.json ↔ 真实 import 图。

背景：module 级边界由 check_module_deps.py（33 modules / 121 edges）+ zmodu 启动校验
（missing dep / cycle）守。复杂 App 内部再按域拆分（shop → catalog/content/marketing/
trade.{cart,address,order,refund,comment,favorite}）后，子域边界此前只是目录约定。
本脚本把它变成可执行规则（见 docs/MODULITH.md）：

  1. 每个 App 可以在 <app>/domains.json 声明 domains（name / path / public / allowed /
     schemas）与 aggregate_dirs（聚合层目录：允许被任何域 import 的顶层组合文件）。
  2. 域内文件只允许 import：同域文件、聚合层文件、src/apps/core.zig 门面、
     src/apps/shared/*、其它 app/module（app 级依赖由 check_module_deps.py 管）。
  3. 跨域 import 必须是「声明 + 走公开面」：源域 allowed 里列了目标域，
     且目标文件属于目标域 public 列表（service.zig / api.zig / model.zig）；
     直接摸别人的 persistence.zig 等私有文件 → 报错。
  4. 声明的 allowed 边必须无环（DAG）；（实际用到的跨域边记在 stats 里，供核对。）
  5. 数据归属：域内 model 的 Schema("Name") 集合 == manifest 的 schemas；各域不重叠；
     app 下全部 Schema() 都必须被某个域认领（无主表 → 报错）。
  6. 目录完整性：app/**/*.zig 必须落在某个域或 aggregate_dirs 里（新域目录不登记 → 报错）。

用法：
  python3 scripts/check_domain_deps.py [src 根，默认 src]
  python3 scripts/check_domain_deps.py --selftest

退出码：0 通过；1 有不一致。
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile

IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')
SCHEMA_RE = re.compile(r'Schema\("([^"]+)"')


def norm(p):
    return p.replace(os.sep, '/')


def _walk_zig(base):
    for dirpath, _dirnames, filenames in os.walk(base):
        for fn in sorted(filenames):
            if fn.endswith('.zig'):
                yield os.path.join(dirpath, fn)


def _domain_of(rel, domain_paths):
    """longest matching domain path for an app-relative file path (or None)."""
    best = None
    for p in domain_paths:
        if rel == p or rel.startswith(p + '/'):
            if best is None or len(p) > len(best):
                best = p
    return best


def load_manifests(root):
    """return [(app, manifest_path)] for every src/apps/<app>/domains.json."""
    apps = os.path.join(root, 'apps')
    out = []
    if not os.path.isdir(apps):
        return out
    for name in sorted(os.listdir(apps)):
        mp = os.path.join(apps, name, 'domains.json')
        if os.path.isfile(mp):
            out.append((name, mp))
    return out


def check_app(root, app, manifest_path):
    """returns (errors, stats). errors = list[str]."""
    errors = []
    stats = {}
    ty = {}

    try:
        with open(manifest_path, encoding='utf-8') as f:
            m = json.load(f)
    except Exception as e:  # noqa: BLE001
        return ['%s: invalid JSON: %s' % (manifest_path, e)], stats

    appdir = os.path.join(root, 'apps', app)
    if not os.path.isdir(appdir):
        return ['%s: app dir %s not found' % (manifest_path, appdir)], stats

    domains = m.get('domains') or []
    by_path = {}
    by_name = {}
    for d in domains:
        name = d.get('name') or ''
        path = (d.get('path') or '').strip('/')
        if not name:
            errors.append('%s: a domain has empty name' % manifest_path)
            continue
        if not path:
            errors.append('%s: domain %s has empty path' % (manifest_path, name))
            continue
        if name in by_name:
            errors.append('%s: duplicate domain name %r' % (manifest_path, name))
        if path in by_path:
            errors.append('%s: duplicate domain path %r' % (manifest_path, path))
        by_name[name] = d
        by_path[path] = d
        if not os.path.isdir(os.path.join(appdir, path)):
            errors.append('%s: domain %s path %s not found' % (manifest_path, name, path))
        pub = d.get('public') or []
        if not pub:
            errors.append('%s: domain %s declares no public files' % (manifest_path, name))
        for pf in pub:
            if not os.path.isfile(os.path.join(appdir, path, pf)):
                errors.append('%s: domain %s public file missing: %s/%s' % (manifest_path, name, path, pf))
        allowed = d.get('allowed') or []
        for a in allowed:
            if a == name:
                errors.append('%s: domain %s may not allow itself' % (manifest_path, name))
            elif a not in by_name:
                errors.append('%s: domain %s allowed target %r is not a declared domain' % (manifest_path, name, a))

    aggregate_dirs = set()
    for a in (m.get('aggregate_dirs') or []):
        aggregate_dirs.add(a.strip('/'))

    # classify every .zig file; find undeclared directories
    domain_files = {name: [] for name in by_name}
    aggregate_files = []
    for f in _walk_zig(appdir):
        rel = norm(os.path.relpath(f, appdir))
        dp = _domain_of(rel, by_path)
        if dp is not None:
            domain_files[by_path[dp]['name']].append(f)
            continue
        dd = norm(os.path.dirname(rel))
        if dd == '.':
            dd = ''
        if dd in aggregate_dirs:
            aggregate_files.append(f)
        else:
            errors.append('%s: %s is in an undeclared directory %r — add a domain to domains.json (or aggregate_dirs)' % (manifest_path, rel, dd))

    # import rules for domain files
    used_edges = set()
    for name, files in domain_files.items():
        d = by_name.get(name) or {}
        allowed = set(d.get('allowed') or [])
        for f in files:
            try:
                text = open(f, encoding='utf-8').read()
            except OSError:
                continue
            for spec in IMPORT_RE.findall(text):
                if not spec.startswith('.'):
                    continue
                tgt = norm(os.path.normpath(os.path.join(os.path.dirname(f), spec)))
                if not tgt.startswith(appdir + os.sep):
                    continue  # core facade / shared / other apps == module-level deps
                if not os.path.isfile(tgt):
                    continue
                trel = norm(os.path.relpath(tgt, appdir))
                tdp = _domain_of(trel, by_path)
                if tdp is None:
                    continue  # aggregate layer: allowed by design
                if tdp == d.get('path'):
                    continue
                tname = by_path[tdp]['name']
                src_rel = norm(os.path.relpath(f, appdir))
                if tname not in allowed:
                    errors.append(
                        '%s: cross-domain import not allowed: %s -> %s (%s) — declare allowed [%r] in domains.json if intended'
                        % (manifest_path, src_rel, tname, trel, tname))
                    continue
                used_edges.add((name, tname))
                rel_in = norm(os.path.relpath(tgt, os.path.join(appdir, tdp)))
                pub = set(by_path[tdp].get('public') or [])
                if rel_in not in pub:
                    errors.append(
                        '%s: cross-domain import must use %s public surface, got private file %s (from %s)'
                        % (manifest_path, tname, rel_in, src_rel))

    # declared allowed graph must be acyclic
    graph = {n: sorted(set(d.get('allowed') or [])) for n, d in by_name.items()}
    color = {}
    stack = []
    cycles = []

    def dfs(u):
        color[u] = 1
        stack.append(u)
        for v in graph.get(u, []):
            if color.get(v, 0) == 0:
                dfs(v)
            elif color.get(v) == 1:
                cycles.append(' -> '.join(stack[stack.index(v):] + [v]))
        stack.pop()
        color[u] = 2

    for n in graph:
        if color.get(n, 0) == 0:
            dfs(n)
    for c in cycles:
        errors.append('%s: allowed-dependency cycle: %s' % (manifest_path, c))

    # schema ownership
    all_shop_schemas = set()
    for f in _walk_zig(appdir):
        try:
            all_shop_schemas.update(SCHEMA_RE.findall(open(f, encoding='utf-8').read()))
        except OSError:
            pass
    claimed = {}
    for name, files in domain_files.items():
        actual = set()
        for f in files:
            try:
                actual.update(SCHEMA_RE.findall(open(f, encoding='utf-8').read()))
            except OSError:
                pass
        want = set(by_name.get(name, {}).get('schemas') or [])
        if actual != want:
            errors.append('%s: schema ownership mismatch for domain %s: declared==actual failed (missing in model: %s; not declared: %s)'
                          % (manifest_path, name, sorted(want - actual), sorted(actual - want)))
        for s in actual:
            if s in claimed and claimed[s] != name:
                errors.append('%s: schema %s owned by both %s and %s' % (manifest_path, s, claimed[s], name))
            claimed[s] = name
    unclaimed = all_shop_schemas - set(claimed)
    if unclaimed:
        errors.append('%s: schemas not owned by any domain: %s' % (manifest_path, sorted(unclaimed)))

    # unused allowed (info only)
    unused_allowed = []
    for name, d in by_name.items():
        for a in (d.get('allowed') or []):
            if (name, a) not in used_edges:
                unused_allowed.append('%s -> %s' % (name, a))

    stats = {
        'app': app,
        'domains': len(by_name),
        'domain_files': sum(len(v) for v in domain_files.values()),
        'aggregate_files': len(aggregate_files),
        'used_edges': sorted('%s -> %s' % e for e in used_edges),
        'unused_allowed': unused_allowed,
        'schemas': len(claimed),
    }
    return errors, stats


def check(root):
    errors = []
    all_stats = []
    manifests = load_manifests(root)
    for app, mp in manifests:
        errs, st = check_app(root, app, mp)
        errors.extend(errs)
        all_stats.append(st)
    return errors, all_stats


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    if '--selftest' in args:
        return selftest()
    root = args[0] if args else 'src'
    errors, all_stats = check(root)
    if errors:
        print('DOMAIN DEPS FAILED:')
        for e in errors:
            print('  -', e)
        return 1
    if not all_stats:
        print('OK: no domains.json manifests (nothing to check)')
        return 0
    for st in all_stats:
        extra = ''
        if st.get('unused_allowed'):
            extra = ' [unused allowed: %s]' % ', '.join(st['unused_allowed'])
        print('OK: %s — %d domains, %d domain files, %d aggregate files, %d schemas owned%s'
              % (st['app'], st['domains'], st['domain_files'], st['aggregate_files'], st['schemas'], extra))
    return 0


# ── selftest ────────────────────────────────────────────────────────────────

_GOOD_MANIFEST = {
    'app': 'demo',
    'aggregate_dirs': ['', 'trade'],
    'domains': [
        {'name': 'a', 'path': 'a', 'public': ['service.zig', 'api.zig', 'model.zig'], 'allowed': [], 'schemas': ['A']},
        {'name': 'trade.b', 'path': 'trade/b', 'public': ['service.zig', 'api.zig', 'model.zig'], 'allowed': [], 'schemas': ['B']},
    ],
}

_A_FILES = {
    'a/model.zig': 'pub const A = Schema("A", .{});\n',
    'a/service.zig': 'pub fn a() void {}\n',
    'a/api.zig': 'pub fn api() void {}\n',
    'a/persistence.zig': 'pub fn priv() void {}\n',
}
_B_FILES = {
    'trade/b/model.zig': 'pub const B = Schema("B", .{});\n',
    'trade/b/service.zig': 'pub fn b() void {}\n',
    'trade/b/api.zig': 'pub fn run() void {}\n',
    'trade/b/persistence.zig': 'pub fn priv() void {}\n',
}
_AGG_FILES = {
    'service.zig': 'pub const a = @import("a/service.zig");\n',
    'trade/service.zig': 'pub const b = @import("b/service.zig");\n',
}


def _fixture(tmp, extra=None, manifest=None):
    root = os.path.join(tmp, 'src')
    files = {}
    files.update(_A_FILES)
    files.update(_B_FILES)
    files.update(_AGG_FILES)
    if extra:
        files.update(extra)
    for rel, body in files.items():
        p = os.path.join(root, 'apps', 'demo', rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, 'w', encoding='utf-8') as f:
            f.write(body)
    mp = os.path.join(root, 'apps', 'demo', 'domains.json')
    with open(mp, 'w', encoding='utf-8') as f:
        json.dump(manifest if manifest is not None else _GOOD_MANIFEST, f)
    return root, mp


def selftest():
    failures = []

    def check(cond, label):
        if cond:
            print('  ok   %s' % label)
        else:
            failures.append(label)
            print('  FAIL %s' % label)

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        root, mp = _fixture(td)
        errs, st = check_app(root, 'demo', mp)
        check(not errs, 'good manifest -> no errors (%s)' % (errs[:2] or 'ok'))
        check(st.get('domains') == 2, '2 domains counted')

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        extra = {'trade/b/service.zig': 'const x = @import("../../a/service.zig");\n'}
        root, mp = _fixture(td, extra)
        errs, _ = check_app(root, 'demo', mp)
        check(any('cross-domain import not allowed' in e for e in errs), 'undeclared cross-domain import caught')

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        extra = {'trade/b/service.zig': 'const x = @import("../../a/persistence.zig");\n'}
        root, mp = _fixture(td, extra)
        errs, _ = check_app(root, 'demo', mp)
        check(any('cross-domain import not allowed' in e for e in errs), 'private-file cross-domain (no allow) caught')
        m = json.loads(json.dumps(_GOOD_MANIFEST))
        m['domains'][1]['allowed'] = ['a']
        json.dump(m, open(mp, 'w', encoding='utf-8'))
        errs, _ = check_app(root, 'demo', mp)
        check(any('public surface' in e for e in errs), 'allowed edge to private file caught')

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        extra = {
            'trade/b/service.zig': 'const x = @import("../../a/service.zig");\n',
            'a/service.zig': 'const y = @import("../trade/b/service.zig");\n',
        }
        m = json.loads(json.dumps(_GOOD_MANIFEST))
        m['domains'][0]['allowed'] = ['trade.b']
        m['domains'][1]['allowed'] = ['a']
        root, mp = _fixture(td, extra, m)
        errs, _ = check_app(root, 'demo', mp)
        check(any('allowed-dependency cycle' in e for e in errs), 'allowed-edge cycle caught')

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        root, mp = _fixture(td, {'a/model.zig': 'pub const A = Schema("Nope", .{});\n'})
        errs, _ = check_app(root, 'demo', mp)
        check(any('schema ownership mismatch' in e for e in errs), 'schema ownership mismatch caught')

    with tempfile.TemporaryDirectory(prefix='zweq_domain_deps_selftest_') as td:
        root, mp = _fixture(td, {'c/x.zig': 'pub const x = 1;\n'})
        errs, _ = check_app(root, 'demo', mp)
        check(any('undeclared directory' in e for e in errs), 'undeclared directory caught')

    if failures:
        print('\ncheck_domain_deps selftest FAILED: %d' % len(failures))
        for f in failures:
            print('  -', f)
        return 1
    print('\ncheck_domain_deps selftest OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
