//! chat 子域模型 — AiSession / AiMessage schema 与行/列表类型（拆分自原 ai/model.zig、ai/persistence.zig）。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

/// A chat session owned by one user (tenant-scoped).
pub const AiSession = Schema("AiSession", .{
    .fields = &.{
        field.Int("user_id"),
        field.Int("tenant_id").Default(1),
        field.String("title").Default(""),
    },
    .indexes = &.{
        index.Named("idx_ai_session_user", &.{"user_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// One message in a session (role: user / assistant / tool).
pub const AiMessage = Schema("AiMessage", .{
    .fields = &.{
        field.Int("session_id"),
        field.String("role").Default("user"),
        field.String("content").Default(""),
        field.String("reasoning_content").Default(""),
    },
    .indexes = &.{
        index.Named("idx_ai_message_session", &.{"session_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const SessionRow = struct {
    id: i64,
    user_id: i64,
    tenant_id: i64,
    title: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: SessionRow, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
    }
};

pub const MessageRow = struct {
    id: i64,
    session_id: i64,
    role: []const u8,
    content: []const u8,
    reasoning_content: []const u8,
    created_at: i64,

    pub fn free(self: MessageRow, allocator: std.mem.Allocator) void {
        allocator.free(self.role);
        allocator.free(self.content);
        allocator.free(self.reasoning_content);
    }
};

pub const SessionListResult = struct {
    items: []SessionRow,
    total: i64,
    pub fn free(self: *SessionListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const MessageListResult = struct {
    items: []MessageRow,
    total: i64,
    pub fn free(self: *MessageListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};
