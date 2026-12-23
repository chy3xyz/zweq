//! ZigModu module `ai` — agentic assistant over platform skills.
//!
//! `domains`：子域边界（modulith，zmodu 0.43.21）。声明是唯一事实来源：
//! zmodu.modulith.verify / zmodu doctor 校验「跨子域 import 必须 allowed 且只走 public」、
//! 子域不得 import 组合层、.owns 的 schema 归属；语义/新增域流程见 docs/MODULITH.md。
//!
//! 共享内核（AiService / AiStore / 共享类型）在 composition root：
//! src/ai_service.zig / src/ai_persistence.zig（子域 import 它们不算 import 组合层）。
//! module 根（api.zig / service.zig / persistence.zig / model.zig）是组合层 + 兼容门面，
//! 只 import 子域 public；子域之间没有任何 import 边（allowed 全空）。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "ai",
    .description = "agentic assistant: providers, skills, chat, approvals, workflow",
    .dependencies = &.{ "audit", "notify", "task", "tenant", "user" },
    .allowed_dependencies = &.{ "audit", "notify", "task", "tenant", "user" },
    .is_internal = false,
    .domains = &.{
        .{
            .name = "providers",
            .path = "providers",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"AiProvider"},
        },
        .{
            .name = "skills",
            .path = "skills",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
        },
        .{
            .name = "chat",
            .path = "chat",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "AiSession", "AiMessage" },
        },
        .{
            .name = "workflow",
            .path = "workflow",
            .public = &.{ "service.zig", "api.zig" },
        },
        .{
            .name = "approvals",
            .path = "approvals",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "AiApproval", "AiRun" },
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
