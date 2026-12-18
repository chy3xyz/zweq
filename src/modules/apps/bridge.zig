//! App Bridge (G2) —— 宿主服务能力出口，给 App sidecar 调用。
//!
//! 路由 /api/v1/apps/{slug}/bridge/{capability} 是 `.auth = .public`（全局 JWT
//! 跳过），由本文件校验 sidecar → host 的 HMAC：
//!
//!   X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature
//!   signature = hex(HMAC-SHA256(app.secret, "{METHOD}\n{path}\n{ts}\n{tenant}"))
//!
//! path 是去掉 query 的请求路径（ctx.path，含 /api/v1 前缀），ts 是 Unix 秒并
//! 允许 ±300s 偏移。capability 必须被 manifest.bridge 声明，否则 403。
//!
//! v1 能力：audit.log（写审计）、setting.get（读站点配置；secret 类 key 不返回）。
//! v2 能力：user.get（按 id 取同租户用户的安全字段）、member.fan（按
//! account_id + openid 取粉丝安全字段）、task.enqueue（只允许入队调用方
//! App 自己命名空间 app.<slug>.* 的任务）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("manifest.zig");
const db_error = @import("../../middleware/db_error.zig");
const task_service_mod = @import("../task/service.zig");
const user_service_mod = @import("../user/service.zig");
const fan_store_mod = @import("../member/persistence.zig");

pub const MAX_SKEW_SECONDS: i64 = 300;
pub const MAX_TASK_PAYLOAD_BYTES: usize = 4096;
pub const MAX_TASK_DELAY_SECONDS: i64 = 7 * 24 * 3600;

// 进程级宿主服务注入（main.zig 装配时 set；bridge 保持无 api.zig 状态字段，
// 避免本就刚好 1800 行的 api.zig 再增长）。
var g_task_svc: ?*task_service_mod.TaskService = null;
var g_user_svc: ?*user_service_mod.UserService = null;
var g_fan_store: ?*fan_store_mod.FanStore = null;

pub fn setTaskService(svc: *task_service_mod.TaskService) void {
    g_task_svc = svc;
}

pub fn setUserService(svc: *user_service_mod.UserService) void {
    g_user_svc = svc;
}

pub fn setFanStore(store: *fan_store_mod.FanStore) void {
    g_fan_store = store;
}

/// 规范签名原文：METHOD\npath\nts\ntenant（message 即此 4 段用 \n 连接）。
pub fn mac(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [32]u8 {
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
    h.update(method);
    h.update("\n");
    h.update(path);
    h.update("\n");
    h.update(ts);
    h.update("\n");
    h.update(tenant);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn signHex(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [64]u8 {
    return std.fmt.bytesToHex(mac(secret, method, path, ts, tenant), .lower);
}

/// 常量时间比较（先解 hex 再逐字节比较）；secret 为空一律失败。
pub fn verifySignature(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8, signature_hex: []const u8) bool {
    if (secret.len == 0 or signature_hex.len != 64) return false;
    var given: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, signature_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, mac(secret, method, path, ts, tenant), given);
}

/// ts 必须是整数（秒），与 now 的差在 ±MAX_SKEW_SECONDS 内。
pub fn timestampFresh(now: i64, ts_text: []const u8) bool {
    if (ts_text.len == 0 or ts_text.len > 20) return false;
    const ts = std.fmt.parseInt(i64, ts_text, 10) catch return false;
    const diff = @as(i128, now) - @as(i128, ts);
    return diff >= -MAX_SKEW_SECONDS and diff <= MAX_SKEW_SECONDS;
}

pub fn hasCapability(bridge: []const []const u8, capability: []const u8) bool {
    for (bridge) |c| {
        if (std.mem.eql(u8, c, capability)) return true;
    }
    return false;
}

/// task.enqueue 只允许调用方 App 自己的命名空间：`app.<slug>.<action>`。
/// `apps.event.deliver` / `mail.send` 等宿主内部任务名一律拒绝，防止 App
/// 伪造内部任务或触发高权限 handler。action 仅允许字母数字和 . _ - :。
pub fn isAllowedTaskName(name: []const u8, slug: []const u8) bool {
    if (slug.len == 0 or name.len == 0 or name.len > 128) return false;
    if (!std.mem.startsWith(u8, name, "app.")) return false;
    const after_app = name[4..];
    if (!std.mem.startsWith(u8, after_app, slug)) return false;
    if (after_app.len <= slug.len + 1) return false;
    if (after_app[slug.len] != '.') return false;
    const action = after_app[slug.len + 1 ..];
    if (action.len == 0) return false;
    for (action) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-' and c != ':') return false;
    }
    return true;
}

/// 明显是 secret 的站点配置 key（按名字保守判定；bridge setting.get 一律拒绝）。
pub fn isSecretSettingKey(key: []const u8) bool {
    var buf: [128]u8 = undefined;
    const n = @min(key.len, buf.len);
    for (key[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const lower = buf[0..n];
    const needles = [_][]const u8{ "secret", "password", "passwd", "token", "private", "credential", "certificate", "cert" };
    for (needles) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return true;
    }
    var it = std.mem.tokenizeAny(u8, lower, "_-.");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "key")) return true;
    }
    return false;
}

const AuditLogReq = struct {
    action: []const u8 = "",
    detail: []const u8 = "",
};

const TaskEnqueueReq = struct {
    name: []const u8 = "",
    payload: []const u8 = "",
    delay_seconds: ?i64 = null,
};

pub fn Bridge(comptime Self: type) type {
    return struct {
        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .POST, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
            .{ .method = .GET, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
        };

        fn reject(ctx: *http.Context, status: u16, msg: []const u8) !void {
            try ctx.sendErrorResponse(status, status, msg);
        }

        fn dispatch(ctx: *http.Context) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = ctx.param("slug") orelse {
                try reject(ctx, 400, "缺少 slug");
                return;
            };
            const capability = ctx.param("capability") orelse {
                try reject(ctx, 400, "缺少 capability");
                return;
            };

            const hdr_slug = ctx.header("X-Zweq-App-Slug") orelse {
                try reject(ctx, 401, "缺少 bridge 认证头");
                return;
            };
            const tenant_text = ctx.header("X-Zweq-Tenant") orelse {
                try reject(ctx, 401, "缺少 bridge 认证头");
                return;
            };
            const ts_text = ctx.header("X-Zweq-Ts") orelse {
                try reject(ctx, 401, "缺少 bridge 认证头");
                return;
            };
            const signature = ctx.header("X-Zweq-Signature") orelse {
                try reject(ctx, 401, "缺少 bridge 认证头");
                return;
            };

            if (!std.mem.eql(u8, hdr_slug, slug)) {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            }
            const tenant = std.fmt.parseInt(i64, tenant_text, 10) catch {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            };
            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            if (!timestampFresh(now, ts_text)) {
                try reject(ctx, 401, "bridge 时间戳超出允许窗口");
                return;
            }

            const app_opt = self.svc.get(tenant, slug) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            };
            defer app.free(self.svc.allocator);

            if (!verifySignature(app.secret, ctx.method.toString(), ctx.path, ts_text, tenant_text, signature)) {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            }
            if (!std.mem.eql(u8, app.status, "active")) {
                try reject(ctx, 403, "App 已停用");
                return;
            }

            var parsed = manifest_mod.parse(self.svc.allocator, app.manifest, slug) catch {
                try reject(ctx, 500, "App manifest 无效");
                return;
            };
            defer parsed.deinit();
            if (!hasCapability(parsed.value.bridge, capability)) {
                try reject(ctx, 403, "bridge 能力未在 manifest.bridge 声明");
                return;
            }

            if (std.mem.eql(u8, capability, "audit.log")) {
                try auditLog(ctx, self, app.id, slug, tenant);
            } else if (std.mem.eql(u8, capability, "setting.get")) {
                try settingGet(ctx, self, &parsed.value, tenant);
            } else if (std.mem.eql(u8, capability, "user.get")) {
                try userGet(ctx, tenant);
            } else if (std.mem.eql(u8, capability, "member.fan")) {
                try memberFan(ctx, tenant);
            } else if (std.mem.eql(u8, capability, "task.enqueue")) {
                try taskEnqueue(ctx, tenant, slug);
            } else {
                try reject(ctx, 403, "未知的 bridge 能力");
            }
        }

        fn auditLog(ctx: *http.Context, self: *Self, app_id: i64, slug: []const u8, tenant: i64) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "audit.log 需要 POST");
                return;
            }
            const audit = self.audit orelse {
                try reject(ctx, 503, "audit 服务未启用");
                return;
            };
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(AuditLogReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const action = std.mem.trim(u8, parsed.value.action, " \t\r\n");
            if (action.len == 0 or action.len > 128) {
                try reject(ctx, 400, "action 不能为空且不超过 128 字节");
                return;
            }
            if (parsed.value.detail.len > 4096) {
                try reject(ctx, 400, "detail 不能超过 4096 字节");
                return;
            }
            const actor = std.fmt.allocPrint(ctx.allocator, "app:{s}", .{slug}) catch return error.OutOfMemory;
            audit.log(0, actor, action, "app", app_id, parsed.value.detail, http.RequestUtil.getRealIp(ctx), true, tenant);
            try ctx.okValue(.{ .logged = true, .action = action });
        }

        fn settingGet(ctx: *http.Context, self: *Self, m: *const manifest_mod.Manifest, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "setting.get 需要 GET");
                return;
            }
            const key = ctx.queryParam("key") orelse {
                try reject(ctx, 400, "缺少 key");
                return;
            };
            if (key.len == 0 or key.len > 128) {
                try reject(ctx, 400, "key 不合法");
                return;
            }
            if (isSecretSettingKey(key) or manifestSecretSetting(m.settings, key)) {
                try reject(ctx, 403, "secret 配置不可通过 bridge 读取");
                return;
            }
            const settings = self.settings orelse {
                try reject(ctx, 503, "setting 服务未启用");
                return;
            };
            const row_opt = settings.get(tenant, key) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "配置不存在");
                return;
            };
            defer row.free(settings.allocator);
            try ctx.okValue(.{ .key = key, .value = row.value });
        }

        fn manifestSecretSetting(settings: []const manifest_mod.Setting, key: []const u8) bool {
            for (settings) |s| {
                if (std.mem.eql(u8, s.key, key) and std.mem.eql(u8, s.type, "secret")) return true;
            }
            return false;
        }

        fn userGet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "user.get 需要 GET");
                return;
            }
            const id_text = ctx.queryParam("id") orelse {
                try reject(ctx, 400, "缺少 id");
                return;
            };
            const id = std.fmt.parseInt(i64, id_text, 10) catch {
                try reject(ctx, 400, "id 不合法");
                return;
            };
            if (id <= 0) {
                try reject(ctx, 400, "id 不合法");
                return;
            }
            const svc = g_user_svc orelse {
                try reject(ctx, 503, "user 服务未启用");
                return;
            };
            const row_opt = svc.getUserById(id) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "用户不存在");
                return;
            };
            defer row.free(svc.store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "用户不存在");
                return;
            }
            // 只返回最小安全字段；不含密码哈希 / token / 其他敏感列。
            try ctx.okValue(.{ .id = row.id, .name = row.name, .email = row.email, .admin = row.admin });
        }

        fn memberFan(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "member.fan 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_text, 10) catch {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (openid.len == 0 or openid.len > 128) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const store = g_fan_store orelse {
                try reject(ctx, 503, "member 服务未启用");
                return;
            };
            const row_opt = store.getByOpenid(tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "粉丝不存在");
                return;
            };
            defer row.free(store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "粉丝不存在");
                return;
            }
            try ctx.okValue(.{ .id = row.id, .openid = row.openid, .nickname = row.nickname, .subscribed = row.subscribed, .points = row.points });
        }

        fn taskEnqueue(ctx: *http.Context, tenant: i64, slug: []const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "task.enqueue 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(TaskEnqueueReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            if (!isAllowedTaskName(parsed.value.name, slug)) {
                try reject(ctx, 400, "task name 必须为 app.<slug>.<action>（仅字母数字及 . _ - :）");
                return;
            }
            if (parsed.value.payload.len > MAX_TASK_PAYLOAD_BYTES) {
                try reject(ctx, 400, "payload 不能超过 4096 字节");
                return;
            }
            const delay = parsed.value.delay_seconds orelse 0;
            if (delay < 0 or delay > MAX_TASK_DELAY_SECONDS) {
                try reject(ctx, 400, "delay_seconds 必须在 0..604800 之间");
                return;
            }
            const svc = g_task_svc orelse {
                try reject(ctx, 503, "task 服务未启用");
                return;
            };
            const now = zigmodu.time.wallClockSeconds(svc.io);
            const available_at: i64 = if (delay > 0) now + delay else 0;
            const id = svc.enqueue(parsed.value.name, parsed.value.payload, available_at, tenant) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            try ctx.okValue(.{ .id = id, .name = parsed.value.name, .delay_seconds = delay, .available_at = available_at });
        }
    };
}
