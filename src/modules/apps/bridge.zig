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

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("manifest.zig");
const db_error = @import("../../middleware/db_error.zig");

pub const MAX_SKEW_SECONDS: i64 = 300;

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
    };
}
