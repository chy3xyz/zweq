#!/usr/bin/env python3
"""模块依赖声明 lint —— module.zig 的 .dependencies 必须等于真实 import 图。

背景（审计发现）：31 个业务模块里 28 个 module.zig 声明 `.dependencies = &.{}`，
但静态交叉 import 大量兄弟模块（api 层注入 UserService/AuditService、service 层
互调、跨模块 persistence 直读等）。声明与事实不符导致 zigmodu 的启动校验
（missing/cycle 检测）形同虚设，依赖环无法被验出。

判定：
  1. 扫 `src/modules/<mod>/**/*.zig` 与 `src/apps/<app>/**/*.zig` 里所有 `@import("...")`
     （两处都只认带 module.zig 的模块目录）；
  2. 相对路径按文件位置归一化后落入 `src/modules/<other>/` 或 `src/apps/<other>/`
     （other != mod）→ 记一条真实依赖；
  3. App → core 的引用走 core 门面（zmodu 0.43.20 后在 `src/apps_core.zig`；旧 `src/apps/core.zig` 兼容）：
     `@import("...core.zig").<namespace>` 记成对门面导出 `<namespace>` 的模块依赖
     （namespace → 模块名 的映射从 core.zig 的
      `pub const <namespace> = @import("../modules/<mod>/root.zig");` 解析）；
     也兼容先 `const core = @import("...core.zig");` 再 `core.<namespace>` 的别名写法；
  4. 解析 module.zig 的 `.dependencies = &.{...}` 得到声明依赖；
  5. 双向 diff：真实存在但未声明 → 报错；声明了但无任何 import 支撑 → 报错。

用法：
  python3 scripts/check_module_deps.py [根目录，默认 src]
退出码 1 表示存在不一致。
"""

from __future__ import annotations  # 兼容 py3.9：仅注解位置使用 PEP 604 联合类型
import os
import re
import sys

IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')
# @import("...core.zig").<namespace> —— App → core 门面引用（直接链式）
FACADE_RE = re.compile(r'@import\("([^"]+)"\)\s*\.\s*([A-Za-z_]\w*)')
# const core = @import("...core.zig"); —— 门面别名（之后 core.<namespace>）
FACADE_ALIAS_RE = re.compile(r'(?:const|var)\s+([A-Za-z_]\w*)\s*=\s*@import\("([^"]+)"\)\s*;')
# pub const <namespace> = @import("../modules/<mod>/root.zig"); —— core.zig 的导出表
FACADE_EXPORT_RE = re.compile(
    r'pub\s+const\s+([A-Za-z_]\w*)\s*=\s*@import\("([^"]+)"\)\s*;'
)
DECL_RE = re.compile(r"\.dependencies\s*=\s*&\.\{(.*?)\}", re.S)
STRING_RE = re.compile(r'"([^"]+)"')


def module_roots(root: str):
    """全部 module 目录：src/modules/<mod> 与 src/apps/<app>（都要求有 module.zig）。"""
    out = []
    for base_name in ("modules", "apps"):
        base = os.path.join(root, base_name)
        if not os.path.isdir(base):
            continue
        for name in sorted(os.listdir(base)):
            mdir = os.path.join(base, name)
            mzig = os.path.join(mdir, "module.zig")
            if os.path.isdir(mdir) and os.path.isfile(mzig):
                out.append((name, mdir, mzig))
    return out


def _rel_parts(path: str):
    return os.path.normpath(path).split(os.sep)


def module_of_path(root: str, path: str, module_names: set):
    """path 落在 src/{modules,apps}/<name>/… 里 → <name>；否则 None。"""
    p = _rel_parts(path)
    r = _rel_parts(root)
    if len(p) > len(r) + 2 and p[:len(r)] == r and p[len(r)] in ("modules", "apps"):
        name = p[len(r) + 1]
        if name in module_names:
            return name
    return None


def facade_namespaces(root: str, module_names: set):
    """解析 src/apps/core.zig：导出字段 → 模块名（只收模块根，db/schema 等不在内）。"""
    core = os.path.join(root, "apps", "core.zig")
    if not os.path.isfile(core):
        # zmodu 0.43.20 适配：core 门面搬到 composition root（src/apps_core.zig），
        # 旧路径保留 fallback。
        core = os.path.join(root, "apps_core.zig")
    mapping = {}
    if not os.path.isfile(core):
        return core, mapping
    with open(core, encoding="utf-8") as f:
        text = f.read()
    for field, target in FACADE_EXPORT_RE.findall(text):
        # 搬迁后 core 在 src/ 顶层，导出目标写作 "modules/..."（无 ./ 前缀）；dot 形式保留兼容。
        if not (target.startswith(".") or target.startswith("modules/") or target.startswith("apps/")):
            continue
        resolved = os.path.normpath(os.path.join(os.path.dirname(core), target))
        name = module_of_path(root, resolved, module_names)
        if name:
            mapping[field] = name
    return core, mapping


def real_dependencies(root, mod, mod_dir, module_names, core_path, facade_map) -> set:
    """扫模块目录内全部 .zig 文件的 @import，归一化后找兄弟模块边。"""
    deps = set()
    for dirpath, _dirnames, filenames in os.walk(mod_dir):
        for name in filenames:
            if not name.endswith(".zig"):
                continue
            path = os.path.join(dirpath, name)
            with open(path, encoding="utf-8") as f:
                text = f.read()

            # App → core 门面：@import("...core.zig").<namespace> / 别名 core.<namespace>
            for target, field in FACADE_RE.findall(text):
                if not target.startswith("."):
                    continue
                resolved = os.path.normpath(os.path.join(dirpath, target))
                if resolved != core_path:
                    continue
                other = facade_map.get(field)
                if other and other != mod:
                    deps.add(other)
            for alias, target in FACADE_ALIAS_RE.findall(text):
                if not target.startswith("."):
                    continue
                resolved = os.path.normpath(os.path.join(dirpath, target))
                if resolved != core_path:
                    continue
                for field in re.findall(r'\b' + re.escape(alias) + r'\.([A-Za-z_]\w*)', text):
                    other = facade_map.get(field)
                    if other and other != mod:
                        deps.add(other)

            for target in IMPORT_RE.findall(text):
                # 只认相对路径 import；包名（zigmodu/zent/zwechat/…）与绝对
                # 模块路径（"modules/…"）不在模块目录文件里出现，出现也跳过。
                if not target.startswith("."):
                    continue
                resolved = os.path.normpath(os.path.join(dirpath, target))
                other = module_of_path(root, resolved, module_names)
                if other and other != mod:
                    deps.add(other)
    return deps


def declared_dependencies(module_zig: str) -> set:
    with open(module_zig, encoding="utf-8") as f:
        text = f.read()
    m = DECL_RE.search(text)
    if not m:
        return set()
    return set(STRING_RE.findall(m.group(1)))


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else "src"
    mods = module_roots(root)

    names = [mod for mod, _mdir, _mzig in mods]
    dupes = sorted({n for n in names if names.count(n) > 1})
    if dupes:
        print(f"重复的模块名（src/modules 与 src/apps 撞名）: {', '.join(dupes)}")
        return 1
    module_names = set(names)

    core_path, facade_map = facade_namespaces(root, module_names)

    problems = 0
    total_edges = 0
    for mod, mod_dir, module_zig in mods:
        real = real_dependencies(
            root, mod, mod_dir, module_names, core_path, facade_map
        )
        total_edges += len(real)
        declared = declared_dependencies(module_zig)
        undeclared = sorted(real - declared)
        unbacked = sorted(declared - real)
        if not undeclared and not unbacked:
            continue
        problems += 1
        print(f"[{mod}] module.zig 声明与真实 import 不一致:")
        for name in undeclared:
            print(f"  未声明: import 了模块 '{name}'，但 .dependencies 未列出")
        for name in unbacked:
            print(f"  无实据: .dependencies 声明了 '{name}'，但模块内无任何 @import")

    if problems:
        print(f"\n共 {problems} 个模块不一致（{len(mods)} 个模块、真实依赖边 {total_edges} 条）。")
        return 1
    print(f"OK: {len(mods)} 个模块依赖声明与真实 import 一致（真实依赖边 {total_edges} 条）。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
