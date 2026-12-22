//! App outbox 管理 API —— failed / DLQ 可见性 + 手动 replay。
//!
//! 单独文件（api.zig 恰好 1800 行，不能净增行）：路由由 api.zig 的
//! `api_routes ++ bridge.routes ++ outbox_api.routes` 拼接。权限走既有 RBAC 码：
//! 列表/统计 apps:read，replay apps:write。
//!
//! - GET  /api/v1/apps/{slug}/outbox?status=failed&limit=50&offset=0
//!   → {items:[{id,event,status,attempts,max_attempts,last_error,available_at,
//!                created_at,updated_at,task_id}],total,status,limit,offset}
//! - GET  /api/v1/apps/{slug}/outbox/stats → {pending,claimed,dispatched,
//!                skipped,failed,total}
//! - POST /api/v1/apps/{slug}/outbox/{id}/replay → {ok:true,id}
//!   failed/skipped → pending（attempts=0、available_at=now、清空 claim/last_error），
//!   随后立即 pollEventOutbox 快路（定时 job 仍兜底）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const db_error = @import("../../../middleware_db_error.zig");
const event_hub = @import("../../app_platform/kernel/event_hub.zig");

const DEFAULT_LIMIT: i64 = 50;
const MAX_LIMIT: i64 = 200;

pub fn OutboxApi(comptime Self: type) type {
    return struct {
        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "apps/{slug}/outbox", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/outbox/stats", .handler = http.wrapHandler(Self, stats), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/outbox/{id}/replay", .handler = http.wrapHandler(Self, replay), .meta = .{ .permission = "apps:write" } },
        };

        const OutboxRowDto = struct {
            id: i64,
            event: []const u8,
            status: []const u8,
            attempts: i64,
            max_attempts: i64,
            last_error: []const u8,
            available_at: i64,
            created_at: i64,
            updated_at: i64,
            task_id: i64,
        };

        fn getSelf(ctx: *http.Context) !*Self {
            return @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
        }

        fn list(ctx: *http.Context) !void {
            const self = try getSelf(ctx);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const slug = ctx.paramStr("slug") catch {
                try ctx.sendErrorResponse(400, 400, "缺少 slug");
                return;
            };
            var status: ?[]const u8 = "failed";
            if (ctx.queryParam("status")) |s| {
                if (s.len == 0 or std.mem.eql(u8, s, "all") or std.mem.eql(u8, s, "*")) {
                    status = null;
                } else if (event_hub.isOutboxStatus(s)) {
                    status = s;
                } else {
                    try ctx.sendErrorResponse(400, 400, "status 只能是 pending/claimed/dispatched/skipped/failed/all");
                    return;
                }
            }
            const limit: usize = @intCast(std.math.clamp(ctx.queryInt(i64, "limit", DEFAULT_LIMIT), 1, MAX_LIMIT));
            const offset: usize = @intCast(std.math.clamp(ctx.queryInt(i64, "offset", 0), 0, 1_000_000));
            const rows = event_hub.listOutbox(self.svc.allocator, self.svc.store, tid, slug, status, limit, offset) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            const total = event_hub.countOutbox(self.svc.store, tid, slug, status) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            var items = std.ArrayList(OutboxRowDto).empty;
            defer items.deinit(ctx.allocator);
            for (rows) |r| {
                try items.append(ctx.allocator, .{
                    .id = r.id,
                    .event = r.event,
                    .status = r.status,
                    .attempts = r.attempts,
                    .max_attempts = r.max_attempts,
                    .last_error = r.last_error,
                    .available_at = r.available_at,
                    .created_at = r.created_at,
                    .updated_at = r.updated_at,
                    .task_id = r.task_id,
                });
            }
            try ctx.okValue(.{
                .items = items.items,
                .total = total,
                .status = status orelse "all",
                .limit = limit,
                .offset = offset,
            });
        }

        fn stats(ctx: *http.Context) !void {
            const self = try getSelf(ctx);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const slug = ctx.paramStr("slug") catch {
                try ctx.sendErrorResponse(400, 400, "缺少 slug");
                return;
            };
            const s = event_hub.outboxStats(self.svc.store, tid, slug) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            try ctx.okValue(.{
                .pending = s.pending,
                .claimed = s.claimed,
                .dispatched = s.dispatched,
                .skipped = s.skipped,
                .failed = s.failed,
                .total = s.total,
            });
        }

        fn replay(ctx: *http.Context) !void {
            const self = try getSelf(ctx);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const slug = ctx.paramStr("slug") catch {
                try ctx.sendErrorResponse(400, 400, "缺少 slug");
                return;
            };
            const id_raw = ctx.paramStr("id") catch {
                try ctx.sendErrorResponse(400, 400, "缺少 id");
                return;
            };
            const id = std.fmt.parseInt(i64, id_raw, 10) catch {
                try ctx.sendErrorResponse(400, 400, "id 不合法");
                return;
            };
            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            const outcome = event_hub.replayOutbox(self.svc.store, tid, slug, id, now) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            switch (outcome) {
                .not_found => {
                    try ctx.sendErrorResponse(404, 404, "outbox 行不存在");
                    return;
                },
                .not_replayable => {
                    try ctx.sendErrorResponse(409, 409, "只有 failed / skipped 的 outbox 行可以 replay");
                    return;
                },
                .replayed => {},
            }
            // 立即跑一次快路认领/投递；定时 job apps.event_outbox 仍会兜底恢复。
            self.svc.pollEventOutbox();
            try ctx.okValue(.{ .ok = true, .id = id });
        }
    };
}
