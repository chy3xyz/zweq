//! skills 子域 API — 平台技能清单（拆分自原 AiApi，处理函数正文逐字搬运）。

const zigmodu = @import("zmodu");
const http = zigmodu.http;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const setAuditActor = ApiT.setAuditActor;

        pub fn skills(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const names = [_][]const u8{ "zweq_user_search", "zweq_task_stats", "zweq_audit_search", "zweq_tenant_list", "zweq_notify_send" };
            try ctx.okValue(.{ .skills = names[0..] });
        }
    };
}
