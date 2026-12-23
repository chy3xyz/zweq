//! File HTTP API — upload/download/list/delete. Uploads require any
//! authenticated user; admins see all files, users see their own.

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware_auth.zig");
const user_svc = @import("../user/service.zig");
const audit_svc = @import("../audit/service.zig");
const service = @import("service.zig");
const db_error = @import("../../middleware_db_error.zig");

/// 上传落盘失败（磁盘满 / 只读 / 无权限 / 设备忙……）的进程级计数。
/// 这些错误不是 DB 错误：不能走 `db_error.sendDbError`（会被归成 `bug` → 500），
/// 而是容量类 503 + Retry-After；本计数供 /metrics 告警（磁盘写满/全挂）。
pub var upload_storage_errors_total = std.atomic.Value(u64).init(0);

/// 存储写入失败判定：按错误名匹配（createFile/writePositionalAll 的 IO 错误）。
fn isStorageFailure(err: anyerror) bool {
    const name = @errorName(err);
    inline for (.{ "AccessDenied", "NoSpaceLeft", "ReadOnlyFileSystem", "NoDevice", "FileTooBig", "DeviceBusy", "SystemResources", "TooManyOpenFiles", "FileBusy", "DiskQuota" }) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

const FileDto = struct {
    id: i64,
    name: []const u8,
    mime: []const u8,
    size_bytes: i64,
    uploader_id: i64,
    tenant_id: i64,
    group_id: i64,
    storage_key: []const u8,
    created_at: i64,
};

fn toDto(row: service.FileRow) FileDto {
    return .{
        .id = row.id,
        .name = row.name,
        .mime = row.mime,
        .size_bytes = row.size_bytes,
        .uploader_id = row.uploader_id,
        .tenant_id = row.tenant_id,
        .group_id = row.group_id,
        .storage_key = row.storage_key,
        .created_at = row.created_at,
    };
}

pub fn FileApi(comptime Service: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        user_svc: *UserService,
        audit: *audit_svc.AuditService,
        default_tenant_id: i64,

        pub const module_name = "file";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .POST, .path = "files", .handler = http.wrapHandler(Self, upload), .meta = .{ .auth = .jwt } },
            .{ .method = .GET, .path = "files", .handler = http.wrapHandler(Self, list), .meta = .{ .auth = .jwt } },
            .{ .method = .GET, .path = "files/{id}", .handler = http.wrapHandler(Self, download), .meta = .{ .auth = .jwt } },
            .{ .method = .DELETE, .path = "files/{id}", .handler = http.wrapHandler(Self, delete), .meta = .{ .auth = .jwt } },
            .{ .method = .POST, .path = "files/groups", .handler = http.wrapHandler(Self, createGroup), .meta = .{ .auth = .jwt } },
            .{ .method = .GET, .path = "files/groups", .handler = http.wrapHandler(Self, listGroups), .meta = .{ .auth = .jwt } },
            .{ .method = .PUT, .path = "files/groups/{id}", .handler = http.wrapHandler(Self, updateGroup), .meta = .{ .auth = .jwt } },
            .{ .method = .DELETE, .path = "files/groups/{id}", .handler = http.wrapHandler(Self, deleteGroup), .meta = .{ .auth = .jwt } },
        };

        pub fn init(svc: *Service, users: *UserService, audit: *audit_svc.AuditService, default_tenant_id: i64) Self {
            return .{ .svc = svc, .user_svc = users, .audit = audit, .default_tenant_id = default_tenant_id };
        }

        fn authUser(ctx: *http.Context, self: *Self) !?struct { id: i64, admin: bool } {
            const uid = ctx.userIdInt(i64) orelse {
                try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
                return null;
            };
            const row_opt = self.user_svc.getUserById(uid) catch {
                try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
                return null;
            };
            const row = row_opt orelse {
                try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
                return null;
            };
            defer row.free(self.svc.allocator);
            try ctx.setAttr("audit_actor", row.name);
            return .{ .id = uid, .admin = row.admin };
        }

        fn upload(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const actor = (try authUser(ctx, self)) orelse return;

            const body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "缺少文件内容");
                return;
            };
            const filename = ctx.header("X-File-Name") orelse "upload.bin";
            const mime = ctx.header("Content-Type") orelse "application/octet-stream";

            const tenant_id = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const group_id = blk: {
                const raw = ctx.header("X-Group-Id") orelse "0";
                break :blk std.fmt.parseInt(i64, raw, 10) catch 0;
            };
            const row = self.svc.save(actor.id, tenant_id, group_id, filename, mime, body) catch |err| switch (err) {
                error.FileTooLarge => {
                    try ctx.sendErrorResponse(413, 413, "文件超过大小限制");
                    return;
                },
                error.InvalidMime => {
                    try ctx.sendErrorResponse(400, 400, "不允许的文件类型");
                    return;
                },
                error.ActiveContent => {
                    // 字节嗅探判定为 SVG/HTML（可执行/可脚本容器）：与"类型不允许"
                    // 分开报，便于排查是声明头伪造而非单纯选了不受支持的类型。
                    try ctx.sendErrorResponse(400, 400, "文件内容不允许（SVG/HTML 等主动内容）");
                    return;
                },
                else => {
                    if (isStorageFailure(err)) {
                        // 磁盘满 / 只读 / 无权限：容量类 → 503 + Retry-After，不进 DB bug 计数。
                        _ = upload_storage_errors_total.fetchAdd(1, .monotonic);
                        std.log.err("[file] POST /api/v1/files 存储写入失败: {s} → 503", .{@errorName(err)});
                        try ctx.setHeader("Retry-After", "1");
                        try ctx.sendErrorResponse(503, 503, "存储暂时不可用，请稍后重试");
                        return;
                    }
                    try db_error.sendDbError(ctx, err);
                    return;
                },
            };
            defer row.free(self.svc.allocator);
            try ctx.okValue(toDto(row));
        }

        fn list(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const actor = (try authUser(ctx, self)) orelse return;

            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const current_tenant = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const owner: ?i64 = if (actor.admin) null else actor.id;
            const tenant_filter: ?i64 = if (actor.admin) blk: {
                const tid = ctx.queryInt(i64, "tenant_id", 0); // harden: ignore tenant-from-query — 仅 actor.admin 分支的跨租户筛选（身份取自 JWT） // audit: ignore b22 — 仅 actor.admin 分支的租户筛选参数，身份取自 JWT（非身份字段）
                break :blk if (tid > 0) tid else null;
            } else current_tenant;
            const sort = zigmodu.http.page.parseSort(ctx, &.{ "name", "size_bytes", "created_at" });
            const sort_col: ?[]const u8 = if (sort) |s| s.column else null;
            const sort_desc = if (sort) |s| s.desc else false;
            const group_id: ?i64 = blk: {
                const gid = ctx.queryInt(i64, "group_id", 0);
                break :blk if (gid > 0) gid else null;
            };
            const mime_prefix: ?[]const u8 = ctx.queryParam("type");

            var result = self.svc.list(params.page, params.page_size, owner, tenant_filter, group_id, mime_prefix, sort_col, sort_desc) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);

            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, FileDto, toDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        fn download(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const actor = (try authUser(ctx, self)) orelse return;

            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的文件 ID");
                return;
            };
            const loaded_opt = self.svc.load(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            var loaded = loaded_opt orelse {
                try ctx.sendErrorResponse(404, 404, "文件不存在");
                return;
            };
            defer loaded.free(self.svc.allocator);

            const current_tenant = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            if (!actor.admin and (loaded.row.uploader_id != actor.id or loaded.row.tenant_id != current_tenant)) {
                try ctx.sendErrorResponse(403, 403, "无权访问该文件");
                return;
            }

            try ctx.text(200, loaded.bytes);
            try ctx.setHeader("Content-Type", loaded.row.mime);
            try ctx.setHeader("X-Content-Type-Options", "nosniff");
            const disposition = try std.fmt.allocPrint(ctx.allocator, "attachment; filename=\"{s}\"", .{loaded.row.name});
            defer ctx.allocator.free(disposition);
            try ctx.setHeader("Content-Disposition", disposition);
        }

        fn delete(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const actor = (try authUser(ctx, self)) orelse return;

            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的文件 ID");
                return;
            };
            const row_opt = self.svc.get(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const row = row_opt orelse {
                try ctx.sendErrorResponse(404, 404, "文件不存在");
                return;
            };
            defer row.free(self.svc.allocator);
            const current_tenant = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            if (!actor.admin and (row.uploader_id != actor.id or row.tenant_id != current_tenant)) {
                try ctx.sendErrorResponse(403, 403, "无权删除该文件");
                return;
            }
            self.svc.delete(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            var d5: [96]u8 = undefined;
            const det5 = try std.fmt.bufPrint(&d5, "删除文件 #{d}", .{id});
            self.audit.log(actor.id, ctx.getAttr("audit_actor") orelse "", "file.delete", "file", id, det5, zigmodu.http.RequestUtil.getRealIp(ctx), true, row.tenant_id);
            try ctx.ok("null");
        }

        // ── Upload groups (image-manager categories) ──

        const GroupInput = struct { group_name: []const u8, sort: ?f64 = null };

        fn createGroup(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            _ = try authUser(ctx, self) orelse return;
            const raw_body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "请求体不能为空");
                return;
            };
            var parsed = std.json.parseFromSlice(GroupInput, self.svc.allocator, raw_body, .{}) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const name = parsed.value.group_name;
            if (name.len == 0) {
                try ctx.sendErrorResponse(400, 400, "分类名称不能为空");
                return;
            }
            const sort = if (parsed.value.sort) |s| @as(i64, @intFromFloat(s)) else 0;
            const tenant_id = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const id = self.svc.createGroup(name, "image", sort, tenant_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            try ctx.okValue(.{ .id = id });
        }

        fn listGroups(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            _ = try authUser(ctx, self) orelse return;
            const tenant_id = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const rows = self.svc.listGroups(tenant_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const GroupDto = struct { id: i64, group_name: []const u8, group_type: []const u8, sort: i64 };
            var dtos = try self.svc.allocator.alloc(GroupDto, rows.len);
            errdefer {
                for (dtos[0..]) |d| {
                    self.svc.allocator.free(d.group_name);
                    self.svc.allocator.free(d.group_type);
                }
                self.svc.allocator.free(dtos);
            }
            for (rows, 0..) |r, i| {
                dtos[i] = .{
                    .id = r.id,
                    .group_name = try self.svc.allocator.dupe(u8, r.group_name),
                    .group_type = try self.svc.allocator.dupe(u8, r.group_type),
                    .sort = r.sort,
                };
            }
            for (rows) |r| r.free(self.svc.allocator);
            self.svc.allocator.free(rows);
            try ctx.okValue(.{ .items = dtos });
        }

        fn updateGroup(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            _ = try authUser(ctx, self) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的分类 ID");
                return;
            };
            const body_json_raw = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "请求体不能为空");
                return;
            };
            var parsed = std.json.parseFromSlice(GroupInput, self.svc.allocator, body_json_raw, .{}) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const name = parsed.value.group_name;
            const sort = if (parsed.value.sort) |s| @as(i64, @intFromFloat(s)) else 0;
            self.svc.updateGroup(id, name, sort) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            try ctx.ok("null");
        }

        fn deleteGroup(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            _ = try authUser(ctx, self) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的分类 ID");
                return;
            };
            const count = self.svc.countGroupFiles(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            if (count > 0) {
                try ctx.sendErrorResponse(400, 400, "该分类下还有文件，无法删除");
                return;
            }
            self.svc.deleteGroup(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            try ctx.ok("null");
        }
    };
}

pub const DefaultFileApi = FileApi(service.FileService, user_svc.UserService);
