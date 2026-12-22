//! workflow 子域 API — 健康工作流触发（拆分自原 AiApi，处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const db_error = @import("../../../middleware_db_error.zig");

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const authUid = ApiT.authUid;
        const setAuditActor = ApiT.setAuditActor;

        pub fn runWorkflow(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const admin_id = authUid(ctx) orelse return;
            const tenant_id = mw.authTenantIdOrDefault(ctx, 1);

            var result = self.svc.runHealthWorkflow(ctx.allocator, admin_id, tenant_id) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer result.deinit();

            const WorkflowStepOut = struct {
                name: []const u8,
                status: []const u8,
                output: []const u8,
            };
            var outs = try ctx.allocator.alloc(WorkflowStepOut, result.steps.items.len);
            defer ctx.allocator.free(outs);
            for (result.steps.items, 0..) |rec, i| {
                outs[i] = .{
                    .name = rec.name,
                    .status = @tagName(rec.status),
                    .output = rec.output,
                };
            }

            try ctx.okValue(.{
                .status = @tagName(result.status),
                .steps = outs,
            });
        }
    };
}
