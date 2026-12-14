#!/usr/bin/env python3
"""分配器归属 lint —— 拦截“用请求 arena 释放非 arena 对象”的一类缺陷。

背景（真实事故）：`ctx.allocator` 是**连接 fiber 的 arena**，Zig 0.17 下
`arena.free()` 是 no-op；而各 store/service 的 `dup*` 用**进程 gpa** 分配行与
字符串。于是 `ctx.allocator.free(store 行)` 会静默泄漏整块（本项目曾一次性
停机报出 631 条 leaked：CSV 导出每次泄漏整页、登录每次泄漏密码哈希）。

为什么必须做成脚本门禁：**单元测试原理上抓不到**——测试里 `ctx.allocator` 与
store 分配器同为 `std.testing.allocator`，两侧同源，不匹配不可见。唯一可行的
判据是静态查“被释放对象的生产者用的是哪个分配器”。

判定（保守，宁可漏报不误报）：
  1. 收集所有 `<X>.free(ctx.allocator)` / `ctx.allocator.free(<X>)` 释放点；
  2. 向上追溯 `<X>` 的生产者（支持一层别名与 `for (...) |x|` 循环绑定）；
  3. 生产者行若出现 `ctx.` / `bindJson` / `allocPrint(ctx` 等“请求作用域或显式
     传入 arena”的痕迹 → 正确，跳过；
  4. 生产者行若是 store/service 取数（`self.store.`/`self.<x>_store.`/`self.svc.`/
     `refs.` / `getUserById` / `listProviders` 之类）且**没有**把 arena 作为实参
     传进去 → 报告；
  5. 其余一律不报（无法判定就不猜）。

用法：
  python3 scripts/check_alloc_owner.py [根目录，默认 src]
  python3 scripts/check_alloc_owner.py --selftest   # 验证 lint 自身不漏（CI 里跑）
退出码 1 表示发现可疑释放点。
"""

from __future__ import annotations  # 兼容 py3.9：仅注解位置使用 PEP 604 联合类型
import os
import re
import sys

FREE_PATTERNS = [
    # defer x.free(ctx.allocator);   /   x.free(ctx.allocator);
    re.compile(r'\.free\(ctx\.allocator\)'),
    # ctx.allocator.free(x)
    re.compile(r'ctx\.allocator\.free\(\s*([A-Za-z_]\w*)\s*\)'),
]

# 生产者行里出现这些 → 属于请求作用域或显式传入 request arena，视为正确。
ARENA_HINTS = (
    'ctx.allocator', 'ctx.bind', 'ctx.multipart', 'ctx.param',
    'Stringify', 'allocPrint(ctx', 'dupe(ctx',
)

# 生产者行里出现这些 → 是 owned copy（归调用方 allocator），不能交给 deinitRow。
# zent 0.73.0 把 `CrudService.get` 更名为 `getOwned` 并给出 `deinitRowWith`。
OWNED_COPY_HINTS = ('getOwned', 'ownedCopy', 'copyOwned')

# 生产者行里出现这些 → 来自长期分配器（store/service/安全模块）。
OWNER_HINTS = (
    'self.store.', 'self.svc.', 'refs.', '_store.', '_svc.',
    # store 上的取数方法（行由 store 的进程分配器 dup，调用方只能用它的分配器释放）。
    # 0.7.x 的支付回调泄漏就是 `settings.get(...)` 的行被 ctx.allocator 释放。
    'settings.get', '.store.get', '.getWechatConfig',
    'getUserById', 'getById', 'getByOpenid', 'getByEmail', 'getPasswordHashById',
    'listProviders', 'listAccounts', 'listOrders', 'listUsers', 'listRolesForUser',
    'listCommissions', 'listKeywords', 'listReplies', 'listBindings', 'listCoupons',
    'listWebhooks', 'listOutlets', 'listArticles', 'listApprovals', 'listRuns',
    'fetchMenu', 'getDatacube', 'miniLogin', 'uploadNews', 'parseConfig',
)

DEF_PAT = re.compile(r'\b(?:var|const)\s+([A-Za-z_]\w*)\s*=\s*(.*)$')
FOR_PAT = re.compile(r'\bfor\s*\(([^)]*)\)\s*\|\s*([A-Za-z_]\w*)\s*(?:,\s*\w+\s*)?\|')
# `if (cert_opt) |cert| { defer cert.free(ctx.allocator); }` —— 捕获绑定也要能追到生产者。
IF_CAPTURE_PAT = re.compile(r'\bif\s*\(\s*(?:try\s+)?([A-Za-z_]\w*)\s*\)\s*\|\s*([A-Za-z_]\w*)\s*\|')


def ident_of_init(init: str) -> str | None:
    """`x = y;` / `x = y orelse ...` / `x = (try f(...)) orelse ...` 里取出被包装的标识符。"""
    m = re.match(r'\(?\s*(?:try\s+)?([A-Za-z_]\w*)\s*\)?\s*(?:orelse|\b)', init)
    return m.group(1) if m else None


def find_origin(lines, idx, var, depth=0):
    """返回 (行号, 该行文本, 来源变量名)；找不到返回 (None, None, var)。"""
    if depth > 3:
        return None, None, var
    for j in range(idx - 1, max(-1, idx - 40), -1):
        m = DEF_PAT.search(lines[j])
        if m and m.group(1) == var:
            init = m.group(2)
            # 单层别名：var x = y;  → 追 y
            if re.fullmatch(r'[A-Za-z_]\w*\s*;?', init) and not init.startswith('try'):
                alias = init.rstrip(';').strip()
                if alias != var:
                    ln, txt, _ = find_origin(lines, j, alias, depth + 1)
                    if ln is not None:
                        return ln, txt, alias
            return j, lines[j].strip(), var
        fm = FOR_PAT.search(lines[j])
        if fm and fm.group(2) == var:
            # for (...) |v| 绑定：追被遍历的集合
            coll = fm.group(1).split(',')[-1].strip()
            return find_origin(lines, j, coll, depth + 1)
        im = IF_CAPTURE_PAT.search(lines[j])
        if im and im.group(2) == var and im.group(1) != var:
            # if (opt) |v| 捕获绑定：追被解包的那个可选值
            ln, txt, _ = find_origin(lines, j, im.group(1), depth + 1)
            if ln is not None:
                return ln, txt, im.group(1)
    return None, None, var


def check_file(path):
    findings = []
    lines = open(path, encoding='utf-8').read().split('\n')
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith('//'):
            continue
        if not any(p.search(line) for p in FREE_PATTERNS):
            continue
        if '.free(ctx.allocator)' in line:
            m = re.search(r'([A-Za-z_]\w*)\.free\(ctx\.allocator\)', line)
            var = m.group(1) if m else None
            if var is None and '|' in line:  # for (rows) |r| r.free(ctx.allocator)
                fm = re.search(r'\|\s*([A-Za-z_]\w*)\s*\|', line)
                var = fm.group(1) if fm else None
        else:
            m = FREE_PATTERNS[1].search(line)
            var = m.group(1) if m else None
        if not var:
            continue
        ln, txt, _ = find_origin(lines, i, var)
        if ln is None:
            continue
        if any(h in txt for h in ARENA_HINTS):
            continue
        if any(h in txt for h in OWNER_HINTS):
            findings.append((path, i + 1, var, ln + 1, txt))
    return findings


def check_owned_copy_deinit(path):
    """镜像规则：`deinitRow/deinitRows` 只能释放**驱动扫描出的**实体。

    `CrudService.getOwned(allocator, …)` / `crud_helpers.ownedCopy(allocator, …)`
    返回的是**调用方 allocator 拥有**的拷贝（zent 0.73.0 起 `getOwned` 用名字
    点明归属，并给出 `EntityClient.deinitRowWith(allocator, &e)` 作为正确释放），
    交给 `deinitRow`（用 client 分配器）就是非法释放——zigmodu 的官方示例正是
    这样把整个服务器打死的（`free of invalid memory`）。
    """
    findings = []
    lines = open(path, encoding='utf-8').read().split('\n')
    call = re.compile(r'\.(?:deinitRow|deinitRows)\(&(\w+)\)')
    for i, line in enumerate(lines):
        if line.strip().startswith('//'):
            continue
        m = call.search(line)
        if not m:
            continue
        var = m.group(1)
        ln, txt, _ = find_origin(lines, i, var)
        if ln is None:
            continue
        if any(h in txt for h in OWNED_COPY_HINTS):
            findings.append((path, i + 1, var, ln + 1, txt))
    return findings


# ── 自检：lint 自己会不会漏（--selftest）─────────────────────────────
# 0.7.x 的支付回调泄漏形状：`if (opt) |x| { defer x.free(ctx.allocator); }`，
# 且生产者是不带 `self.` 前缀的 `settings.get(...)`。规则改动后必须仍能报出它。
SELFTEST_LEAKY = """const std = @import("std");
fn handle(ctx: *Ctx, settings: *SettingStore) !void {
    const cert_opt = settings.get(1, "wechat_pay_platform_cert") catch null;
    if (cert_opt) |cert| {
        defer cert.free(ctx.allocator);
        _ = cert;
    }
}
"""

SELFTEST_CLEAN = """const std = @import("std");
fn handle(ctx: *Ctx, settings: *SettingStore) !void {
    const cert_opt = settings.get(1, "wechat_pay_platform_cert") catch null;
    if (cert_opt) |cert| {
        defer cert.free(settings.allocator);
        _ = cert;
    }
}
"""


def selftest() -> int:
    import tempfile

    with tempfile.TemporaryDirectory() as d:
        leaky = os.path.join(d, 'leaky.zig')
        clean = os.path.join(d, 'clean.zig')
        with open(leaky, 'w', encoding='utf-8') as f:
            f.write(SELFTEST_LEAKY)
        with open(clean, 'w', encoding='utf-8') as f:
            f.write(SELFTEST_CLEAN)
        flagged = check_file(leaky)
        clean_findings = check_file(clean)

    ok = len(flagged) == 1 and len(clean_findings) == 0
    print(
        "selftest: %s（泄漏样例报出 %d 处，期望 1；正确样例报出 %d 处，期望 0）"
        % ('OK' if ok else 'FAILED', len(flagged), len(clean_findings))
    )
    return 0 if ok else 1


def main():
    if len(sys.argv) > 1 and sys.argv[1] == '--selftest':
        return selftest()
    root = sys.argv[1] if len(sys.argv) > 1 else 'src'
    all_findings = []
    owned_findings = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for fn in filenames:
            if fn.endswith('.zig'):
                p = os.path.join(dirpath, fn)
                all_findings.extend(check_file(p))
                owned_findings.extend(check_owned_copy_deinit(p))
    rc = 0
    if all_findings:
        print("分配器归属 lint 失败：以下释放点用的是请求 arena，但对象由长期分配器生产")
        print("（arena.free 是 no-op → 静默泄漏；请改用拥有者分配器）\n")
        for path, line, var, pline, txt in all_findings:
            print(f"  {path}:{line}  free(ctx.allocator) 的对象 `{var}` 生产于 {path}:{pline}")
            print(f"      {txt}")
        print(f"\n共 {len(all_findings)} 处")
        rc = 1
    if owned_findings:
        print("\n分配器归属 lint 失败：`deinitRow` 用在了 owned copy 上")
        print("（owned copy 归调用方 allocator；用 `deinitRowWith(allocator, &e)` 释放）\n")
        for path, line, var, pline, txt in owned_findings:
            print(f"  {path}:{line}  deinitRow(&{var})，而 `{var}` 生产于 {path}:{pline}")
            print(f"      {txt}")
        print(f"\n共 {len(owned_findings)} 处")
        rc = 1
    if rc == 0:
        print("✓ 分配器归属 lint 通过（无“arena 释放长期分配器对象”，无“deinitRow 释放 owned copy”）")
    return rc


if __name__ == '__main__':
    sys.exit(main())
