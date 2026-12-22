//! approvals 子域模型 — 人工审批与 run 审计 schema/行类型（拆分自原 ai/model.zig、ai/persistence.zig）。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

/// Human-in-the-loop approval queue for write skills (e.g. notify.send).
pub const AiApproval = Schema("AiApproval", .{
    .fields = &.{
        field.Int("session_id"),
        field.Int("requested_by"),
        field.String("skill_name").Default(""),
        field.String("args").Default(""),
        field.String("status").Default("pending"),
        field.Int("approved_by").Default(0),
        field.Int("approved_at").Default(0),
    },
    .indexes = &.{
        index.Named("idx_ai_approval_session", &.{"session_id"}),
        index.Named("idx_ai_approval_status", &.{"status"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// Durable record of every agent/workflow run (metrics & audit).
pub const AiRun = Schema("AiRun", .{
    .fields = &.{
        field.Int("session_id").Default(0),
        field.Int("user_id"),
        field.Int("tenant_id").Default(1),
        field.String("kind").Default("chat"),
        field.String("prompt").Default(""),
        field.String("model").Default(""),
        field.Int("tokens_in").Default(0),
        field.Int("tokens_out").Default(0),
        field.Int("steps").Default(0),
        field.Int("tool_calls").Default(0),
        field.Int("tool_errors").Default(0),
        field.String("status").Default("ok"),
        field.String("err_msg").Default(""),
    },
    .indexes = &.{
        index.Named("idx_ai_run_user", &.{"user_id"}),
        index.Named("idx_ai_run_session", &.{"session_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ApprovalRow = struct {
    id: i64,
    session_id: i64,
    requested_by: i64,
    skill_name: []const u8,
    args: []const u8,
    status: []const u8,
    approved_by: i64,
    approved_at: i64,
    created_at: i64,

    pub fn free(self: ApprovalRow, allocator: std.mem.Allocator) void {
        allocator.free(self.skill_name);
        allocator.free(self.args);
        allocator.free(self.status);
    }
};

pub const RunRow = struct {
    id: i64,
    session_id: i64,
    user_id: i64,
    tenant_id: i64,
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

    pub fn free(self: RunRow, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        allocator.free(self.prompt);
        allocator.free(self.model);
        allocator.free(self.status);
        allocator.free(self.err);
    }
};

pub const ApprovalListResult = struct {
    items: []ApprovalRow,
    total: i64,
    pub fn free(self: *ApprovalListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const RunListResult = struct {
    items: []RunRow,
    total: i64,
    pub fn free(self: *RunListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

/// Daily token usage for quota checks (sum by user).
pub const QuotaAgg = struct {
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
};
