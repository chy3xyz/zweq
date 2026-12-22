//! workflow 子域服务 — 平台健康工作流编排（拆分自原 AiService，正文逐字搬运）。

const std = @import("std");
const ai = @import("zmodu").ai;

const host = @import("../../../ai_service.zig");
const AiService = host.AiService;
const PERM_ADMIN = host.PERM_ADMIN;

// ── Workflow ───────────────────────────────────────────────────────────

/// 平台健康工作流:任务统计 + 租户列表两个只读技能编排(无 LLM 步骤)。
pub fn runHealthWorkflow(self: *AiService, allocator: std.mem.Allocator, user_id: i64, tenant_id: i64) !ai.workflow.WorkflowResult {
    var workflow = ai.workflow.Workflow.init(&self.registry, &.{
        .{ .name = "task_stats", .kind = .{ .skill = .{ .name = "zweq_task_stats", .args = .{ .object = .{} } } } },
        .{ .name = "tenant_list", .kind = .{ .skill = .{ .name = "zweq_tenant_list", .args = .{ .object = .{} } } } },
    });
    var skill_ctx = ai.SkillContext{
        .allocator = allocator,
        .tenant_id = tenant_id,
        .user_id = user_id,
        .userdata = &self.refs,
        .permissions = &.{PERM_ADMIN},
    };
    return workflow.run(allocator, &skill_ctx);
}
