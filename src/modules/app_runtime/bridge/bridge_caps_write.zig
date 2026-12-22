//! App Bridge 写能力：audit.log / task.enqueue / member.fan.login。
//! comptime Mixin(Self) 模式，handler 正文自 bridge.zig 逐字搬运。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_error = @import("../../../middleware_db_error.zig");
const types = @import("bridge_types.zig");
const reject = @import("bridge_shared.zig").reject;

const MAX_TASK_PAYLOAD_BYTES = types.MAX_TASK_PAYLOAD_BYTES;
const MAX_TASK_DELAY_SECONDS = types.MAX_TASK_DELAY_SECONDS;
const isAllowedTaskName = types.isAllowedTaskName;
const taskService = types.taskService;
const fanStore = types.fanStore;
const fanLoginIssuer = types.fanLoginIssuer;

pub fn Mixin(comptime SelfT: type) type {
    return struct {
        const Self = SelfT;

        const AuditLogReq = struct {
            action: []const u8 = "",
            detail: []const u8 = "",
        };

        const TaskEnqueueReq = struct {
            name: []const u8 = "",
            payload: []const u8 = "",
            delay_seconds: ?i64 = null,
        };

        const FanLoginReq = struct {
            account_id: i64,
            openid: []const u8,
        };

        pub fn auditLog(ctx: *http.Context, self: *Self, app_id: i64, slug: []const u8, tenant: i64, idem_key: ?[]const u8) !void {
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
            try finishWrite(ctx, self, tenant, slug, "audit.log", idem_key, .{ .logged = true, .action = action });
        }

        pub fn taskEnqueue(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, idem_key: ?[]const u8) !void {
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
            const svc = taskService() orelse {
                try reject(ctx, 503, "task 服务未启用");
                return;
            };
            const now = zigmodu.time.wallClockSeconds(svc.io);
            const available_at: i64 = if (delay > 0) now + delay else 0;
            const id = svc.enqueue(parsed.value.name, parsed.value.payload, available_at, tenant) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            try finishWrite(ctx, self, tenant, slug, "task.enqueue", idem_key, .{ .id = id, .name = parsed.value.name, .delay_seconds = delay, .available_at = available_at });
        }

        /// 写能力成功响应的统一出口：带 Idempotency-Key → 先存 data JSON，再返回同一份 data。
        pub fn finishWrite(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, capability: []const u8, idem_key: ?[]const u8, value: anytype) !void {
            if (idem_key) |key| {
                const json = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{});
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                if (self.svc.store.putIdempotency(tenant, slug, capability, key, json, now)) |_| {} else |err| {
                    std.log.warn("[bridge] Idempotency-Key 存储失败 cap={s} err={s}", .{ capability, @errorName(err) });
                }
                try ctx.ok(json);
                return;
            }
            try ctx.okValue(value);
        }

        /// member.fan.login：旧 shop cLogin（content.zig）——fan get-or-create
        /// （nickname "小程序用户" / subscribed true，now = 宿主钟）后签 fan JWT
        /// （roles=["fan"]、tenant aud "0"）。返回 {token}。
        pub fn memberFanLogin(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, idem_key: ?[]const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "member.fan.login 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(FanLoginReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const account_id = parsed.value.account_id;
            const openid = parsed.value.openid;
            if (account_id <= 0) {
                try reject(ctx, 400, "account_id 不合法");
                return;
            }
            if (openid.len == 0 or openid.len > 128) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const store = fanStore() orelse {
                try reject(ctx, 503, "member 服务未启用");
                return;
            };
            const sec = fanLoginIssuer() orelse {
                try reject(ctx, 503, "token 签发服务未启用");
                return;
            };

            const fan_opt = store.getByOpenid(tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (fan_opt) |row| {
                row.free(store.allocator);
            } else {
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                _ = store.upsert(tenant, account_id, openid, "", "小程序用户", "", true, now, now) catch |err| {
                    try db_error.sendDbError(ctx, err);
                    return;
                };
            }
            const token = sec.module.generateTokenWithTenant(openid, &.{"fan"}, "0") catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer sec.module.allocator.free(token);
            try finishWrite(ctx, self, tenant, slug, "member.fan.login", idem_key, .{ .token = token });
        }
    };
}
