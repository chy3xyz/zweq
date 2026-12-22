//! approvals 子域 API — 人工审批 / run 列表 / Prometheus 指标（拆分自原 AiApi，处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const service = @import("../../../ai_service.zig");
const db_error = @import("../../../middleware_db_error.zig");

const ApprovalDto = struct {
    id: i64,
    session_id: i64,
    requested_by: i64,
    skill_name: []const u8,
    args: []const u8,
    status: []const u8,
    created_at: i64,
};

fn toApprovalDto(row: service.ApprovalRow) ApprovalDto {
    return .{
        .id = row.id,
        .session_id = row.session_id,
        .requested_by = row.requested_by,
        .skill_name = row.skill_name,
        .args = row.args,
        .status = row.status,
        .created_at = row.created_at,
    };
}

const RunDto = struct {
    id: i64,
    session_id: i64,
    user_id: i64,
    kind: []const u8,
    prompt: []const u8,
    model: []const u8,
    tokens_in: i64,
    tokens_out: i64,
    steps: i64,
    tool_calls: i64,
    tool_errors: i64,
    status: []const u8,
    err: []const u8,
    created_at: i64,
};

fn toRunDto(row: service.RunRow) RunDto {
    return .{
        .id = row.id,
        .session_id = row.session_id,
        .user_id = row.user_id,
        .kind = row.kind,
        .prompt = row.prompt,
        .model = row.model,
        .tokens_in = row.tokens_in,
        .tokens_out = row.tokens_out,
        .steps = row.steps,
        .tool_calls = row.tool_calls,
        .tool_errors = row.tool_errors,
        .status = row.status,
        .err = row.err,
        .created_at = row.created_at,
    };
}

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const authUid = ApiT.authUid;
        const setAuditActor = ApiT.setAuditActor;

        // ── Approvals / runs / metrics ──

        pub fn listApprovals(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const status = ctx.queryParam("status");
            var result = self.svc.store.listApprovals(status, params.page, params.page_size) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            // 行与数组由 `AiStore.dupApproval`/`listApprovals` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer result.free(self.svc.store.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, ApprovalDto, toApprovalDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        fn resolveApproval(ctx: *http.Context, approve: bool) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const admin_id = authUid(ctx) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Approval ID");
                return;
            };
            const done = self.svc.approve(ctx.allocator, id, admin_id, approve) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (!done) {
                try ctx.sendErrorResponse(400, 400, "该审批已处理或不存在");
                return;
            }
            try ctx.ok("null");
        }

        pub fn approveApproval(ctx: *http.Context) !void {
            return resolveApproval(ctx, true);
        }

        pub fn rejectApproval(ctx: *http.Context) !void {
            return resolveApproval(ctx, false);
        }

        pub fn listRuns(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const uid = ctx.queryInt(i64, "user_id", 0); // harden: ignore tenant-from-query — ai:read 的按 user 筛选（非身份） // audit: ignore b22
            var result = self.svc.store.listRuns(if (uid > 0) uid else null, params.page, params.page_size) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            // 行与数组由 `AiStore.dupRun`/`listRuns` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer result.free(self.svc.store.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, RunDto, toRunDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn metrics(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            var snapshot = self.svc.currentAgentMetrics();
            var ai_metrics = zigmodu.ai.observability.AiMetrics{ .agent = &snapshot };
            const body = try ai_metrics.toPrometheusFormat(ctx.allocator);
            defer ctx.allocator.free(body);
            try ctx.text(200, body);
        }
    };
}
