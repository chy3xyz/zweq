#!/usr/bin/env python3
"""scripts/new_app.py — 生成 builtin App 脚手架（草稿模式，不自动注册）。

用法：
  python3 scripts/new_app.py <slug> <name> --wire [--title TITLE] [--description TEXT]
                             [--version VERSION] [--dry-run] [--force]
  python3 scripts/new_app.py --selftest

生成 src/apps/<slug>/ 下的 7 个文件：
  app.zig           BuiltinApp 描述符（1 个 module：<slug> -> host_module <slug>）
  module.zig        zmodu Module info（dependencies = audit + user，与 api.zig 的实际 import 对齐）
  root.zig          barrel
  model.zig         zent schema-as-code 最小示例（<Pascal>Record）
  persistence.zig   <Pascal>Store：list / create 示例
  service.zig       <Pascal>Service：list / create 示例
  api.zig           <Pascal>Api：同 checkin/vote 的 comptime 泛型 Api 形状，2 条 route

**默认（不带 --wire）**：不自动接线，并在目录里留一个 .scaffold 草稿标记（check_builtin_apps.py 会跳过），
刚生成完 zig build test 与各 lint 仍是绿的；照最后打印的 checklist 手动接线后删 .scaffold。
**带 --wire**：自动接线 apps_registry.zig / schema.zig / main.zig / wiring_services.zig / wiring_http.zig /
modules/permission/catalog/catalog.zig（均在 src/ 下；nav 可选不动）并删 .scaffold；任何 anchor 不匹配 → 不改任何宿主文件。
接线点以 docs/NEW_APP.md 与现有 App（checkin / vote）的写法为准。

退出码：0 成功；2 校验失败（slug/name 非法、重名、保留名、目录已存在等）；3 wire anchor 不匹配。
仅用 Python 3 标准库。
"""
from __future__ import annotations

import argparse
import pathlib
import re
import string
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent

SLUG_RE = re.compile(r'^[a-z][a-z0-9_]{0,31}$')

# src/apps 下不是 App 目录的目录（core 门面小件）。
NON_APP_DIRS = {'shared'}

# 与 core module 重名 / 占住 src/apps 顶层文件的命名，一律不用。
RESERVED_SLUGS = {'module', 'apps', 'core', 'registry', 'types', 'shared'}

# 草稿标记：scripts/check_builtin_apps.py 认这个文件名；接线完成后删掉它，
# 该 App 才会进入 builtin registry 的不变量检查 / 计数。
DRAFT_MARKER = '.scaffold'

DRAFT_MARKER_TEXT = (
    '# scaffold draft created by scripts/new_app.py — not registered yet.\n'
    '# scripts/check_builtin_apps.py skips this directory while this file exists.\n'
    '# After wiring (registry/main/schema/permission/nav), delete this file.\n'
)


class ScaffoldError(Exception):
    """校验失败：给 CLI 打印人类可读的错误（退出码 2）。"""


def pascal_case(slug: str) -> str:
    return ''.join(part[:1].upper() + part[1:] for part in slug.split('_') if part)


def zig_literal(text: str) -> str:
    """把任意文本变成合法的 Zig 字符串字面量（双引号）。"""
    out = ['"']
    for ch in text:
        if ch == '\\':
            out.append('\\\\')
        elif ch == '"':
            out.append('\\"')
        elif ch == '\n':
            out.append('\\n')
        elif ch == '\r':
            out.append('\\r')
        elif ch == '\t':
            out.append('\\t')
        elif ord(ch) < 0x20 or ord(ch) == 0x7F:
            out.append('\\x%02x' % ord(ch))
        else:
            out.append(ch)
    out.append('"')
    return ''.join(out)


def _clean_text(value: str, label: str) -> str:
    v = value.strip()
    if not v:
        raise ScaffoldError('%s 不能为空' % label)
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in v):
        raise ScaffoldError('%s 不能包含控制字符 / 换行' % label)
    return v


def _existing_app_slugs(root: pathlib.Path) -> dict[str, pathlib.Path]:
    """src/apps/*/app.zig 里已经声明过的 .slug -> 文件路径。"""
    out: dict[str, pathlib.Path] = {}
    apps_dir = root / 'src' / 'apps'
    if not apps_dir.is_dir():
        return out
    for f in sorted(apps_dir.glob('*/app.zig')):
        try:
            text = f.read_text(encoding='utf-8')
        except OSError:
            continue
        m = re.search(r'\.slug\s*=\s*"([^"]+)"', text)
        if m:
            out[m.group(1)] = f
    return out


def _registry_text(root: pathlib.Path) -> str:
    p = root / 'src' / 'apps_registry.zig'
    try:
        return p.read_text(encoding='utf-8') if p.is_file() else ''
    except OSError:
        return ''


def _module_name_owners(root: pathlib.Path) -> dict[str, pathlib.Path]:
    """src/{modules,apps}/*/module.zig 里 Module.info.name -> 文件路径。"""
    out: dict[str, pathlib.Path] = {}
    for base in ('modules', 'apps'):
        d = root / 'src' / base
        if not d.is_dir():
            continue
        for mf in sorted(d.glob('*/module.zig')):
            try:
                text = mf.read_text(encoding='utf-8')
            except OSError:
                continue
            m = re.search(r'\.name\s*=\s*"([^"]+)"', text)
            if m:
                out.setdefault(m.group(1), mf)
    return out


def validate_request(root: pathlib.Path, slug: str, name: str, title: str | None,
                     description: str | None, version: str | None,
                     force: bool) -> dict[str, str]:
    """校验 + 清洗参数。失败抛 ScaffoldError。返回清洗后的字段。"""
    if not SLUG_RE.fullmatch(slug):
        raise ScaffoldError(
            'slug %r 非法：必须匹配 ^[a-z][a-z0-9_]{0,31}$（小写字母开头，a-z0-9_，<=32 字符）' % slug
        )
    if slug in RESERVED_SLUGS:
        raise ScaffoldError(
            'slug %r 是保留名（%s），不能用作 builtin App slug' % (slug, ', '.join(sorted(RESERVED_SLUGS)))
        )
    if slug.endswith('_') or '__' in slug:
        raise ScaffoldError("slug %r 不能以 '_' 结尾或包含 '__'（PascalCase -> snake_case 要能干净往返）" % slug)

    name_text = _clean_text(name, 'name')
    title_text = _clean_text(title if title is not None else name_text, 'title')
    desc_text = _clean_text(description if description is not None else name_text, 'description')
    version_text = _clean_text(version if version is not None else '1.0.0', 'version')

    target = root / 'src' / 'apps' / slug

    if target.exists():
        if not force:
            raise ScaffoldError(
                '目录已存在：src/apps/%s（拒绝覆盖；只对带 .scaffold 标记的草稿可加 --force）' % slug
            )
        if not (target / DRAFT_MARKER).is_file():
            raise ScaffoldError(
                '目录已存在且不是草稿（缺 .scaffold）：src/apps/%s —— 拒绝 --force 覆盖已接线的 App' % slug
            )

    # 已存在别的描述符 / registry 里引用过的 slug → 拒绝（--force 也只允许覆盖同一草稿目录）。
    for other_slug, f in _existing_app_slugs(root).items():
        if other_slug == slug and f.parent != target:
            raise ScaffoldError('slug %r 已被 %s 的描述符占用' % (slug, f.relative_to(root)))

    reg = _registry_text(root)
    if ('"%s"' % slug) in reg or ('%s/app.zig' % slug) in reg or ('%s.app' % slug) in reg:
        if not (target / DRAFT_MARKER).is_file():
            raise ScaffoldError('slug %r 已在 src/apps_registry.zig 中出现（已注册？）' % slug)

    # 模块名与 core module / 既有 App module 撞名（check_module_deps.py 会报重复模块）。
    if (root / 'src' / 'modules' / slug).exists():
        raise ScaffoldError('slug %r 与 core module src/modules/%s 撞名' % (slug, slug))
    owner = _module_name_owners(root).get(slug)
    if owner is not None and owner.parent != target:
        try:
            rel = owner.relative_to(root)
        except ValueError:
            rel = owner
        raise ScaffoldError('模块名 %r 已被 %s 的 Module.info.name 占用' % (slug, rel))

    return {
        'slug': slug,
        'name': name_text,
        'title': title_text,
        'description': desc_text,
        'version': version_text,
    }


def _templates(slug: str, name: str, title: str, description: str, version: str) -> dict[str, str]:
    pascal = pascal_case(slug)
    rec = pascal + 'Record'
    row = pascal + 'RecordRow'
    rec_info = rec + 'Info'
    list_result = pascal + 'ListResult'
    store = pascal + 'Store'
    service = pascal + 'Service'
    err = pascal + 'Error'
    api = pascal + 'Api'
    default_api = 'Default' + pascal + 'Api'
    rec_dto = pascal + 'RecordDto'
    create_req = 'Create' + pascal + 'Req'
    table = slug + '_record'

    values = {
        'slug': slug,
        'name': name,
        'slug_lit': zig_literal(slug),
        'name_lit': zig_literal(name),
        'title_lit': zig_literal(title),
        'desc_lit': zig_literal(description),
        'version_lit': zig_literal(version),
        'Pascal': pascal,
        'Rec': rec,
        'RecInfo': rec_info,
        'Row': row,
        'ListResult': list_result,
        'Store': store,
        'Service': service,
        'Err': err,
        'Api': api,
        'DefaultApi': default_api,
        'RecDto': rec_dto,
        'CreateReq': create_req,
        'table': table,
    }

    app_zig = """//! builtin App 描述符：$slug —— 只声明元数据（不放实现代码）。
//! 由 scripts/new_app.py 生成：先处于 .scaffold 草稿模式，接线后再删标记。
//! app module 名 -> 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = $slug_lit,
    .name = $name_lit,
    .version = $version_lit,
    .description = $desc_lit,
    .modules = &.{
        .{ .name = $slug_lit, .host_module = $slug_lit, .title = $title_lit },
    },
};
"""

    module_zig = """//! ZigModu module $slug — $name builtin App（scripts/new_app.py 脚手架）。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = $slug_lit,
    .description = $desc_lit,
    // 依赖声明必须与真实 @import 一致（scripts/check_module_deps.py）。
    // 当前 api.zig 经 src/apps_core.zig 门面引用 user / audit，所以只列这两个；
    // 增删 core 门面引用后记得同步这一行。
    .dependencies = &.{ "audit", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
"""

    root_zig = """//! Barrel re-exports for module $slug.
pub const model = @import("model.zig");
pub const persistence = @import("persistence.zig");
pub const service = @import("service.zig");
pub const api = @import("api.zig");
pub const module = @import("module.zig");
"""

    model_zig = """//! zent schema-as-code — $name（$slug）脚手架。
//!
//! 把 $Rec 接进 src/schema.zig（约定 <slug>_graph）之后才会建表；
//! 字段改动请同步 src/schema.zig 的 buildGraph 列表。
const zent = @import("zent");
const field = zent.core.field;
const Schema = zent.core.schema.Schema;

pub const $Rec = Schema("$Rec", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("title"),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
"""

    persistence_zig = """//! Persistence over the zent Client — $name（$slug）脚手架。
//! 最小示例：list / create 一张 $table 表（model.zig 的 $Rec）。
const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const schema = @import("../../apps_core.zig").schema;

const graph = zent.codegen.graph.buildGraph(&.{model.$Rec});
pub const infos = graph.types;
pub const Client = schema.Client;
pub const $RecInfo = infos[0];

pub const $Row = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    title: []const u8,
    created_at: i64,

    pub fn free(self: $Row, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
    }
};

pub const $ListResult = struct {
    items: []$Row,
    total: i64,

    pub fn free(self: *$ListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const $Store = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) $Store {
        return .{ .allocator = allocator, .client = client };
    }

    fn dup(self: *$Store, e: anytype) !$Row {
        const title = try self.allocator.dupe(u8, e.title);
        errdefer self.allocator.free(title);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .account_id = e.account_id,
            .title = title,
            .created_at = e.created_at orelse 0,
        };
    }

    pub fn list(self: *$Store, page: usize, page_size: usize, tenant_id: i64) !$ListResult {
        var q = self.client.$table.Query();
        defer q.deinit();
        const preds = self.client.$table.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});

        var paged = try q.paged(page, page_size);
        defer paged.deinit();

        var out = try self.allocator.alloc($Row, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dup(e);
            n += 1;
        }
        return .{ .items = out, .total = paged.total };
    }

    pub fn create(self: *$Store, tenant_id: i64, account_id: i64, title: []const u8, now: i64) !i64 {
        var row = try crud.create(self.client.$table, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .title = title,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.$table.deinitRow(&row);
        return row.id;
    }
};
"""

    service_zig = """//! $name service — $slug 脚手架（list / create 示例）。
const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");
const db_mod = @import("../../apps_core.zig").db;

pub const $Row = persist.$Row;
pub const $ListResult = persist.$ListResult;

pub const $Err = error{
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

pub const $Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.$Store,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.$Store) $Service {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    pub fn list(self: *$Service, page: usize, page_size: usize, tenant_id: i64) $Err!$ListResult {
        return self.store.list(page, page_size, tenant_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn create(self: *$Service, tenant_id: i64, account_id: i64, title: []const u8) $Err!i64 {
        const now = zigmodu.time.wallClockSeconds(self.io);
        return self.store.create(tenant_id, account_id, title, now) catch |db_err| return db_mod.toServiceError(db_err);
    }
};
"""

    api_zig = """//! Admin-facing $slug API — $name 脚手架（list / create 示例）。
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../apps_core.zig").middleware.auth;
const user_svc = @import("../../apps_core.zig").user.service;
const audit_svc = @import("../../apps_core.zig").audit.service;
const db_error = @import("../../apps_core.zig").middleware.db_error;
const shared_api_auth = @import("../../apps_shared_auth.zig");

const service = @import("service.zig");

const $RecDto = struct {
    id: i64,
    account_id: i64,
    title: []const u8,
    created_at: i64,
};

fn toDto(row: service.$Row) $RecDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .title = row.title,
        .created_at = row.created_at,
    };
}

const $CreateReq = struct {
    account_id: i64,
    title: []const u8,
};

pub fn $Api(comptime Service: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        user_svc: *UserService,
        audit: *audit_svc.AuditService,
        default_tenant_id: i64,

        pub const module_name = $slug_lit;
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "$slug/items", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "$slug:read" } },
            .{ .method = .POST, .path = "$slug/items", .handler = http.wrapHandler(Self, create), .meta = .{ .permission = "$slug:write" } },
        };

        pub fn init(svc: *Service, users: *UserService, audit: *audit_svc.AuditService, default_tenant_id: i64) Self {
            return .{ .svc = svc, .user_svc = users, .audit = audit, .default_tenant_id = default_tenant_id };
        }

        fn setAuditActor(ctx: *http.Context, self: *Self) !void {
            return shared_api_auth.setAuditActor(Self, ctx, self);
        }

        fn list(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try setAuditActor(ctx, self);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.list(params.page, params.page_size, tid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, $RecDto, toDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        fn create(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const req = ctx.bindJson($CreateReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.title);
            const id = self.svc.create(tid, req.account_id, req.title) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "$slug.create", "$slug", id, "create", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }
    };
}

pub const $DefaultApi = $Api(service.$Service, user_svc.UserService);
"""

    return {
        'app.zig': string.Template(app_zig).substitute(values),
        'module.zig': string.Template(module_zig).substitute(values),
        'root.zig': string.Template(root_zig).substitute(values),
        'model.zig': string.Template(model_zig).substitute(values),
        'persistence.zig': string.Template(persistence_zig).substitute(values),
        'service.zig': string.Template(service_zig).substitute(values),
        'api.zig': string.Template(api_zig).substitute(values),
        DRAFT_MARKER: DRAFT_MARKER_TEXT,
    }


def generate(root: pathlib.Path, slug: str, name: str, *, title: str | None = None,
             description: str | None = None, version: str | None = None,
             dry_run: bool = False, force: bool = False) -> list[pathlib.Path]:
    """校验并生成 src/apps/<slug>/ 脚手架。返回生成文件路径（dry-run 时也返回但不落盘）。"""
    cleaned = validate_request(root, slug, name, title, description, version, force)
    files = _templates(cleaned['slug'], cleaned['name'], cleaned['title'], cleaned['description'], cleaned['version'])
    target = root / 'src' / 'apps' / cleaned['slug']
    paths = [target / rel for rel in files]
    if dry_run:
        return paths
    target.mkdir(parents=True, exist_ok=True)
    for rel, body in files.items():
        (target / rel).write_text(body, encoding='utf-8')
    return paths


def print_checklist(slug: str) -> None:
    p = pascal_case(slug)
    print("""
剩余手动步骤（脚本不自动接线；完成后再删 .scaffold）：
 1. src/apps_registry.zig：顶部加 const %s = @import("apps/%s/app.zig");，all 里加 %s.app,。
    （数量是动态的——不再需要改测试或 check_builtin_apps.py 里的计数。）
 2. src/schema.zig：加 const %s_model = @import("apps/%s/model.zig");，buildGraph 里加 %sRecord，
    infos 追加 %s_graph.types（照 checkin / vote 的写法）。
 3. src/main.zig：顶部 const %s = @import("apps/%s/root.zig");；migrate 列表加 %s.persistence.infos；
    zigmodu.Application.init 的 module 列表加 %s.module。
 4. src/wiring_services.zig：照 checkin / vote 的写法 —— State 加 %s_store / %s_svc 字段，
    init 里构造 %s.persistence.%sStore.init(...) 与 %s.service.%sService.init(...)。
 5. src/wiring_http.zig：照 checkin / vote 的写法 —— HttpState 加 %s_api 字段并构造，
    再 try v1_scope.mount(%s.api.%sApi(...), &self.%s_api);。
 6. src/modules/permission/catalog/catalog.zig：加 {{ .module = "%s", .action = "read" }} 与 "write"
    （与 api.zig 的 permission 对齐）。
 7. 可选 src/nav_catalog.zig：加一条 permission = "%s:read" 的导航项。
 8. 订阅 gate：按 host_module="%s" 自动生效（app_subscription.byHostModule，无需改 core）；
    scripts/gate/ 里补一块 402 -> subscribe legacy 200 -> 200；同步 docs/APP_PLATFORM.md / CHANGELOG.md。
 9. 接线完成后 rm src/apps/%s/.scaffold（check_builtin_apps.py 才会把它算进去），然后跑：
    zig build；zig build test --summary all；zig fmt --check src；python3 scripts/check_builtin_apps.py；
    python3 scripts/check_module_deps.py src。
""" % (
        slug, slug, slug,
        slug, slug, p, slug,
        slug, slug, slug, slug,
        slug, slug, slug, p, slug, p,
        slug, slug, p, slug,
        slug,
        slug,
        slug,
        slug,
    ))


def print_summary(root: pathlib.Path, slug: str, name: str, title: str, description: str,
                  paths: list[pathlib.Path], dry_run: bool) -> None:
    rel_target = 'src/apps/' + slug
    print('new_app: %s — %s' % (slug, name))
    print('  target: %s%s' % (rel_target, '  (dry-run: 未写入)' if dry_run else ''))
    print('  descriptor: slug=%s  host_module=%s  module.title=%s' % (slug, slug, title))
    print('  description: %s' % description)
    print('  files:')
    for p in paths:
        label = 'draft marker' if p.name == DRAFT_MARKER else p.suffix.lstrip('.') or 'file'
        print('    %s' % p.relative_to(root))
    print('  draft: 已写 %s，check_builtin_apps.py 会跳过该目录（未注册，不破坏 zig build test）' % DRAFT_MARKER)
    print()



# ─────────────────────────────────────────────────────────────────────────────
# --wire: 自动接线（registry / schema / main / wiring / permission）
# ─────────────────────────────────────────────────────────────────────────────

def _insert_after_line(text: str, anchor: str, addition: str):
    """anchor 必须恰好出现一次；把 addition 插到其所在行之后。返回 (new_text, error)。"""
    n = text.count(anchor)
    if n != 1:
        return None, 'anchor 出现 %d 次（期望 1）: %r' % (n, anchor[:80])
    i = text.find(anchor)
    j = text.find('\n', i)
    if j < 0:
        j = len(text) - 1
    return text[:j + 1] + addition + text[j + 1:], None


def wire(root: pathlib.Path, slug: str, dry_run: bool = False) -> list[str]:
    """把 src/apps/<slug>/ 接进宿主 6 个文件；返回 errors（空 = 成功）。

    全部 anchor 命中才会写盘（避免半接线状态）：apps_registry.zig / schema.zig /
    main.zig / wiring_services.zig / wiring_http.zig / modules/permission/catalog/catalog.zig。
    成功后删除 .scaffold（check_builtin_apps.py 才会把它算进去）。
    """
    p = pascal_case(slug)
    rels = ['src/apps_registry.zig', 'src/schema.zig', 'src/main.zig',
            'src/wiring_services.zig', 'src/wiring_http.zig',
            'src/modules/permission/catalog/catalog.zig']
    texts = {}
    for rel in rels:
        fp = root / rel
        if not fp.is_file():
            return ['%s: 文件不存在（--root 指向的是 zweq 仓库根吗？）' % rel]
        texts[rel] = fp.read_text(encoding='utf-8')

    errors = []

    def edit(rel, anchor, addition, label):
        new, err = _insert_after_line(texts[rel], anchor, addition)
        if new is None:
            errors.append('%s [%s]: %s' % (rel, label, err))
        else:
            texts[rel] = new

    # 1) src/apps_registry.zig —— import + all 数组
    edit('src/apps_registry.zig', 'const points = @import("apps/points/app.zig");',
         'const %s = @import("apps/%s/app.zig");\n' % (slug, slug), 'import')
    edit('src/apps_registry.zig', '    points.app,', '    %s.app,\n' % slug, 'all')

    # 2) src/schema.zig —— model import + graph + infos 链
    edit('src/schema.zig', 'const points_model = @import("apps/points/model.zig");',
         'const %s_model = @import("apps/%s/model.zig");\n' % (slug, slug), 'import')
    infos_anchor = 'pub const infos = graph.types ++'
    if texts['src/schema.zig'].count(infos_anchor) != 1:
        errors.append('src/schema.zig: 找不到 infos 链（%r）' % infos_anchor)
    else:
        sz = texts['src/schema.zig']
        sz = sz.replace(infos_anchor,
                        'const %s_graph = zent.codegen.graph.buildGraph(&.{%s_model.%sRecord});\n\n%s'
                        % (slug, slug, p, infos_anchor), 1)
        i = sz.find(infos_anchor)
        j = sz.find(';', i)
        if j < 0:
            errors.append('src/schema.zig: infos 链找不到结尾分号')
        else:
            sz = sz[:j].rstrip() + ' ++\n    %s_graph.types' % slug + sz[j:]
            texts['src/schema.zig'] = sz

    # 3) src/main.zig —— import + migrate infos + module 列表
    edit('src/main.zig', 'const points = @import("apps/points/root.zig");',
         'const %s = @import("apps/%s/root.zig");\n' % (slug, slug), 'import')
    edit('src/main.zig', '        app_platform.persistence.infos,',
         '        %s.persistence.infos,\n' % slug, 'migrate infos')
    edit('src/main.zig', '        app_runtime.module,',
         '        %s.module,\n' % slug, 'module list')

    # 4) src/wiring_services.zig —— import + State 字段 + init
    edit('src/wiring_services.zig', 'const points = @import("apps/points/root.zig");',
         'const %s = @import("apps/%s/root.zig");\n' % (slug, slug), 'import')
    edit('src/wiring_services.zig', '    points_svc: points.service.PointsService,',
         '    %s_store: %s.persistence.%sStore,\n    %s_svc: %s.service.%sService,\n'
         % (slug, slug, p, slug, slug, p), 'State fields')
    edit('src/wiring_services.zig', '        self.points_svc = points.service.PointsService.init(',
         '        self.%s_store = %s.persistence.%sStore.init(allocator, deps.store_env.client);\n'
         '        self.%s_svc = %s.service.%sService.init(allocator, io, &self.%s_store);\n'
         % (slug, slug, p, slug, slug, p, slug), 'State.init')

    # 5) src/wiring_http.zig —— import + HttpState 字段 + init + mount
    edit('src/wiring_http.zig', 'const points = @import("apps/points/root.zig");',
         'const %s = @import("apps/%s/root.zig");\n' % (slug, slug), 'import')
    edit('src/wiring_http.zig', '    points_api: points.api.PointsApi(points.service.PointsService, user.service.UserService),',
         '    %s_api: %s.api.%sApi(%s.service.%sService, user.service.UserService),\n'
         % (slug, slug, p, slug, p), 'HttpState field')
    edit('src/wiring_http.zig', '        self.points_api = points.api.PointsApi(',
         '        self.%s_api = %s.api.%sApi(@TypeOf(svc_state.%s_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.%s_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);\n'
         % (slug, slug, p, slug, slug), 'HttpState.init')
    edit('src/wiring_http.zig', '        try v1_scope.mount(points.api.PointsApi(',
         '        try v1_scope.mount(%s.api.%sApi(@TypeOf(svc_state.%s_svc), @TypeOf(svc_state.user_svc)), &self.%s_api);\n'
         % (slug, p, slug, slug), 'v1 mount')

    # 6) permission catalog —— read + write
    edit('src/modules/permission/catalog/catalog.zig', '    .{ .module = "points", .action = "write" },',
         '    .{ .module = "%s", .action = "read" },\n    .{ .module = "%s", .action = "write" },\n'
         % (slug, slug), 'permission entries')

    if errors:
        return errors
    if dry_run:
        return []
    for rel, text in texts.items():
        (root / rel).write_text(text, encoding='utf-8')
    marker = root / 'src' / 'apps' / slug / '.scaffold'
    if marker.exists():
        marker.unlink()
    return []


def _selftest() -> int:
    failures: list[str] = []

    def check(cond: bool, label: str) -> None:
        if cond:
            print('  ok   %s' % label)
        else:
            failures.append(label)
            print('  FAIL %s' % label)

    with tempfile.TemporaryDirectory(prefix='zweq_new_app_selftest_') as td:
        root = pathlib.Path(td)
        (root / 'src' / 'apps').mkdir(parents=True)
        (root / 'src' / 'modules').mkdir(parents=True)
        registry = root / 'src' / 'apps_registry.zig'
        registry_sentinel = '// registry sentinel — must not be touched\n'
        registry.write_text(registry_sentinel, encoding='utf-8')
        schema = root / 'src' / 'schema.zig'
        schema_sentinel = '// schema sentinel — must not be touched\n'
        schema.write_text(schema_sentinel, encoding='utf-8')
        mainf = root / 'src' / 'main.zig'
        main_sentinel = '// main sentinel — must not be touched\n'
        mainf.write_text(main_sentinel, encoding='utf-8')

        paths = generate(root, 'sample_app', '示例应用', title='示例标题', description='示例描述')
        target = root / 'src' / 'apps' / 'sample_app'
        expected = {'app.zig', 'module.zig', 'root.zig', 'model.zig', 'persistence.zig',
                    'service.zig', 'api.zig', DRAFT_MARKER}
        check({p.name for p in target.iterdir()} == expected, '生成 7 个 .zig + .scaffold 标记')
        check(paths and all(p.is_file() for p in paths), 'generate() 返回已落盘的路径')
        app_zig = (target / 'app.zig').read_text(encoding='utf-8')
        module_zig = (target / 'module.zig').read_text(encoding='utf-8')
        api_zig = (target / 'api.zig').read_text(encoding='utf-8')
        model_zig = (target / 'model.zig').read_text(encoding='utf-8')
        check('.slug = "sample_app"' in app_zig and '.host_module = "sample_app"' in app_zig,
              'app.zig: slug + host_module = slug')
        check('.name = "示例应用"' in app_zig and '.title = "示例标题"' in app_zig,
              'app.zig: name + title')
        check('.dependencies = &.{ "audit", "user" }' in module_zig, 'module.zig: dependencies = audit + user')
        check('pub fn SampleAppApi(comptime Service: type, comptime UserService: type) type' in api_zig,
              'api.zig: comptime 泛型 Api 形状')
        check('pub const module_name = "sample_app"' in api_zig, 'api.zig: module_name = slug')
        check('.permission = "sample_app:read"' in api_zig and '.permission = "sample_app:write"' in api_zig,
              'api.zig: read/write permission meta')
        check('pub const SampleAppRecord = Schema("SampleAppRecord"' in model_zig,
              'model.zig: PascalCase schema 名')
        check(registry.read_text(encoding='utf-8') == registry_sentinel, 'registry.zig 未被改动')
        check(schema.read_text(encoding='utf-8') == schema_sentinel, 'schema.zig 未被改动')
        check(mainf.read_text(encoding='utf-8') == main_sentinel, 'main.zig 未被改动')

        dry_paths = generate(root, 'dry_run_app', 'Dry Run App', dry_run=True)
        check(len(dry_paths) == 8 and not (root / 'src' / 'apps' / 'dry_run_app').exists(),
              'dry-run: 返回路径但不落盘')

        bad_slugs = ['Bad', '1bad', 'has-dash', 'a' * 33, '_leading', 'foo__bar', 'trail_']
        for bad in bad_slugs:
            try:
                generate(root, bad, 'Bad')
            except ScaffoldError:
                pass
            else:
                check(False, '拒绝非法 slug %r' % bad)
        check(True, '拒绝非法 slug（%d 例）' % len(bad_slugs))

        for reserved in ('module', 'apps'):
            try:
                generate(root, reserved, 'Reserved')
            except ScaffoldError as e:
                check('保留名' in str(e), '拒绝保留名 %s' % reserved)
            else:
                check(False, '拒绝保留名 %s' % reserved)

        try:
            generate(root, 'sample_app', '重复')
        except ScaffoldError:
            check(True, '拒绝已存在目录（不带 --force）')
        else:
            check(False, '拒绝已存在目录（不带 --force）')

        generate(root, 'sample_app', '示例应用 2', force=True)
        check('.name = "示例应用 2"' in (target / 'app.zig').read_text(encoding='utf-8'),
              '--force 可重写带 .scaffold 的草稿')

        (root / 'src' / 'modules' / 'taken').mkdir()
        try:
            generate(root, 'taken', 'Taken')
        except ScaffoldError as e:
            check('撞名' in str(e), '拒绝与 src/modules/ 撞名')
        else:
            check(False, '拒绝与 src/modules/ 撞名')

        other = root / 'src' / 'apps' / 'other'
        other.mkdir()
        (other / 'app.zig').write_text('const types = @import("../types.zig");\nconst app: types.BuiltinApp = .{ .slug = "taken_slug" };\n', encoding='utf-8')
        try:
            generate(root, 'taken_slug', 'Taken Slug')
        except ScaffoldError as e:
            check('占用' in str(e), '拒绝已在别的描述符里的 slug')
        else:
            check(False, '拒绝已在别的描述符里的 slug')

        registry.write_text('const ghost = @import("ghost/app.zig");\n', encoding='utf-8')
        try:
            generate(root, 'ghost', 'Ghost')
        except ScaffoldError as e:
            check('registry.zig' in str(e), '拒绝 registry.zig 已引用的 slug')
        else:
            check(False, '拒绝 registry.zig 已引用的 slug')
        registry.write_text(registry_sentinel, encoding='utf-8')

        # .scaffold 存在 → 该目录仍可被 --force 覆盖；去掉标记后 --force 必须拒绝。
        (target / DRAFT_MARKER).unlink()
        try:
            generate(root, 'sample_app', 'Wired', force=True)
        except ScaffoldError:
            check(True, '去掉 .scaffold 后 --force 拒绝覆盖已接线目录')
        else:
            check(False, '去掉 .scaffold 后 --force 拒绝覆盖已接线目录')

        # wire 临时 fixture：路径与 anchor 对齐真实仓库结构，验证 6 处宿主文件接线。
        wire_root = root / 'wire_fixture'
        (wire_root / 'src' / 'apps').mkdir(parents=True)
        (wire_root / 'src' / 'modules' / 'permission' / 'catalog').mkdir(parents=True)
        wire_fixtures = {
            'src/apps_registry.zig': (
                'const points = @import("apps/points/app.zig");\n'
                'pub const all = [_]BuiltinApp{\n'
                '    points.app,\n'
                '};\n'
            ),
            'src/schema.zig': (
                'const points_model = @import("apps/points/model.zig");\n'
                'pub const infos = graph.types ++\n'
                '    points_graph.types;\n'
            ),
            'src/main.zig': (
                'const points = @import("apps/points/root.zig");\n'
                'const migrate = .{\n'
                '        app_platform.persistence.infos,\n'
                '};\n'
                'const modules = .{\n'
                '        app_runtime.module,\n'
                '};\n'
            ),
            'src/wiring_services.zig': (
                'const points = @import("apps/points/root.zig");\n'
                'pub const State = struct {\n'
                '    points_svc: points.service.PointsService,\n'
                '};\n'
                'pub fn init() void {\n'
                '        self.points_svc = points.service.PointsService.init(allocator, io, &self.points_store, &self.fan_store);\n'
                '}\n'
            ),
            'src/wiring_http.zig': (
                'const points = @import("apps/points/root.zig");\n'
                'pub const HttpState = struct {\n'
                '    points_api: points.api.PointsApi(points.service.PointsService, user.service.UserService),\n'
                '};\n'
                'pub fn init() void {\n'
                '        self.points_api = points.api.PointsApi(@TypeOf(svc_state.points_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.points_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);\n'
                '        try v1_scope.mount(points.api.PointsApi(@TypeOf(svc_state.points_svc), @TypeOf(svc_state.user_svc)), &self.points_api);\n'
                '}\n'
            ),
            'src/modules/permission/catalog/catalog.zig': (
                'pub const entries = [_]Entry{\n'
                '    .{ .module = "points", .action = "write" },\n'
                '};\n'
            ),
        }
        for rel, body in wire_fixtures.items():
            (wire_root / rel).write_text(body, encoding='utf-8')
        generate(wire_root, 'wired_app', 'Wired App')
        wire_errs = wire(wire_root, 'wired_app')
        check(not wire_errs, 'wire 在临时 fixture 上 anchor 全部命中%s' % ('' if not wire_errs else ': %s' % wire_errs[:2]))
        reg_text = (wire_root / 'src' / 'apps_registry.zig').read_text(encoding='utf-8')
        check('const wired_app = @import("apps/wired_app/app.zig");' in reg_text
              and '    wired_app.app,' in reg_text, 'wire 写入 apps_registry（import + all）')
        check(not (wire_root / 'src' / 'apps' / 'wired_app' / '.scaffold').exists(),
              'wire 成功后删除 .scaffold')

        # zig fmt --check（有 zig 才跑；只检查生成出来的目录，不碰仓库）。
        import shutil
        import subprocess
        zig = shutil.which('zig')
        if zig:
            generate(root, 'fmt_app', 'Format Check App', dry_run=False)
            r = subprocess.run([zig, 'fmt', '--check', str(root / 'src' / 'apps' / 'fmt_app')],
                               capture_output=True, text=True)
            check(r.returncode == 0, 'zig fmt --check 生成文件（未格式化则失败）: %s' % (r.stderr.strip() or r.stdout.strip() or 'ok'))
        else:
            print('  skip zig fmt --check（PATH 里没有 zig）')

    # wire 锚点 canary：对真实仓库做一次 dry-run（只读）：anchor 文本漂移时这里先红。
    if (ROOT / 'src' / 'wiring_http.zig').is_file():
        errs = wire(ROOT, 'selftest_probe', dry_run=True)
        check(not errs, 'wire 锚点在真实仓库全部命中（dry-run）%s' % ('' if not errs else ': %s' % errs[:2]))
    if failures:
        print('\nnew_app selftest FAILED: %d failure(s)' % len(failures))
        for f in failures:
            print('  - %s' % f)
        return 1
    print('\nnew_app selftest OK')
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog='new_app.py',
        description='生成 src/apps/<slug>/ builtin App 脚手架（.scaffold 草稿，不自动注册）。',
    )
    p.add_argument('slug', nargs='?', help='App slug（^[a-z][a-z0-9_]{0,31}$）')
    p.add_argument('name', nargs='?', help='App 显示名（BuiltinApp.name，例如 优惠券）')
    p.add_argument('--title', default=None, help='module title（默认 = name）')
    p.add_argument('--description', default=None, help='描述（默认 = name）')
    p.add_argument('--version', default=None, help='版本号（默认 1.0.0）')
    p.add_argument('--dry-run', action='store_true', help='只校验 + 打印，不写文件')
    p.add_argument('--force', action='store_true', help='仅允许覆盖带 .scaffold 的草稿目录')
    p.add_argument('--wire', action='store_true', help='生成后自动接线（registry/schema/main/wiring/permission）并删除 .scaffold')
    p.add_argument('--selftest', action='store_true', help='在临时目录跑脚手架自测（不碰仓库）')
    p.add_argument('--root', default=None, help=argparse.SUPPRESS)
    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.selftest:
        return _selftest()

    if args.slug is None or args.name is None:
        parser.error('需要 <slug> <name>（或 --selftest）')

    root = pathlib.Path(args.root).resolve() if args.root else ROOT

    try:
        paths = generate(root, args.slug, args.name, title=args.title, description=args.description,
                         version=args.version, dry_run=args.dry_run, force=args.force)
    except ScaffoldError as e:
        print('new_app: error: %s' % e, file=sys.stderr)
        return 2

    cleaned = validate_request(root, args.slug, args.name, args.title,
                               args.description, args.version, True)
    print_summary(root, args.slug, cleaned['name'], cleaned['title'], cleaned['description'],
                  paths, args.dry_run)
    if args.dry_run:
        print('dry-run：没有写入任何文件。去掉 --dry-run 才会生成。')
        if args.wire:
            errs = wire(root, args.slug, dry_run=True)
            if errs:
                print('wire 锚点检查失败：', file=sys.stderr)
                for e in errs:
                    print('  - ' + e, file=sys.stderr)
                return 3
            print('wire 锚点检查通过（dry-run，未改宿主文件）。')
        print_checklist(args.slug)
        return 0

    if args.wire:
        errs = wire(root, args.slug)
        if errs:
            print('new_app: wire 失败 —— 未改任何宿主文件；脚手架仍在，修好 anchor 后可重试，或手动接线：', file=sys.stderr)
            for e in errs:
                print('  - ' + e, file=sys.stderr)
            print_checklist(args.slug)
            return 3
        print('wire: 已接线 apps_registry / schema / main / wiring_services / wiring_http / permission，并删除 .scaffold。')
        print('下一步： zig build && zig build test --summary all && python3 scripts/check_builtin_apps.py')
        return 0

    print_checklist(args.slug)
    return 0


if __name__ == '__main__':
    sys.exit(main())
