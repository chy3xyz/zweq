//! AI HTTP API 聚合出口 —— `AiApi` 宿主、共享鉴权辅助、routes[] 与按域 handler 混入。
//!
//! 各域 handler 在 <domain>/api.zig（providers / chat / approvals / workflow / skills）；
//! 本文件是 module 根组合层，只 import 子域 public 面；子域不 import 本文件。

const zigmodu = @import("zmodu");
const http = zigmodu.http;

pub fn AiApi(comptime AiSvcT: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *AiSvcT,
        user_svc: *UserService,

        pub const module_name = "ai";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            // C 端（H5 / 小程序）AI 助手：不建 session、不落库，匿名 user_id=0 走同一 AI 引擎。
            // 配额 / 并发舱壁 / 熔断仍由 AiService 统一控制。
            .{ .method = .POST, .path = "app/ai/chat", .handler = http.wrapHandler(Self, appChat), .meta = .{ .auth = .public } },
            .{ .method = .GET, .path = "ai/sessions", .handler = http.wrapHandler(Self, listSessions), .meta = .{ .auth = .jwt } },
            .{ .method = .POST, .path = "ai/sessions", .handler = http.wrapHandler(Self, createSession), .meta = .{ .auth = .jwt } },
            .{ .method = .GET, .path = "ai/sessions/{id}/messages", .handler = http.wrapHandler(Self, listMessages), .meta = .{ .auth = .jwt } },
            .{ .method = .POST, .path = "ai/sessions/{id}/chat", .handler = http.wrapHandler(Self, chat), .meta = .{ .auth = .jwt } },
            .{ .method = .DELETE, .path = "ai/sessions/{id}", .handler = http.wrapHandler(Self, deleteSession), .meta = .{ .auth = .jwt } },
            .{ .method = .GET, .path = "ai/providers", .handler = http.wrapHandler(Self, listProviders), .meta = .{ .permission = "ai:read" } },
            .{ .method = .POST, .path = "ai/providers", .handler = http.wrapHandler(Self, createProvider), .meta = .{ .permission = "ai:write" } },
            .{ .method = .PUT, .path = "ai/providers/{id}", .handler = http.wrapHandler(Self, updateProvider), .meta = .{ .permission = "ai:write" } },
            .{ .method = .DELETE, .path = "ai/providers/{id}", .handler = http.wrapHandler(Self, deleteProvider), .meta = .{ .permission = "ai:write" } },
            .{ .method = .POST, .path = "ai/providers/{id}/check", .handler = http.wrapHandler(Self, checkProvider), .meta = .{ .permission = "ai:write" } },
            .{ .method = .GET, .path = "ai/approvals", .handler = http.wrapHandler(Self, listApprovals), .meta = .{ .permission = "ai:read" } },
            .{ .method = .POST, .path = "ai/approvals/{id}/approve", .handler = http.wrapHandler(Self, approveApproval), .meta = .{ .permission = "ai:write" } },
            .{ .method = .POST, .path = "ai/approvals/{id}/reject", .handler = http.wrapHandler(Self, rejectApproval), .meta = .{ .permission = "ai:write" } },
            .{ .method = .GET, .path = "ai/runs", .handler = http.wrapHandler(Self, listRuns), .meta = .{ .permission = "ai:read" } },
            .{ .method = .POST, .path = "ai/workflow/run", .handler = http.wrapHandler(Self, runWorkflow), .meta = .{ .permission = "ai:write" } },
            .{ .method = .GET, .path = "ai/metrics", .handler = http.wrapHandler(Self, metrics), .meta = .{ .permission = "ai:read" } },
            .{ .method = .GET, .path = "ai/skills", .handler = http.wrapHandler(Self, skills), .meta = .{ .permission = "ai:read" } },
        };

        pub fn init(svc: *AiSvcT, users: *UserService) Self {
            return .{ .svc = svc, .user_svc = users };
        }

        pub fn authUid(ctx: *http.Context) ?i64 {
            return ctx.userIdInt(i64);
        }

        pub fn setAuditActor(ctx: *http.Context, self: *Self) !void {
            if (ctx.getAttr("audit_actor")) |a| {
                if (a.len > 0) return; // tokenVersionGuard 已查到同一行
            }
            const uid = authUid(ctx) orelse return;
            const row_opt = self.user_svc.getUserById(uid) catch return;
            const row = row_opt orelse return;
            defer row.free(self.user_svc.store.allocator);
            try ctx.setAttr("audit_actor", row.name);
        }

        // ── 处理函数按子域混入（正文见 <domain>/api.zig）──────────
        const h_providers = @import("providers/api.zig").Mixin(Self);
        const h_chat = @import("chat/api.zig").Mixin(Self);
        const h_approvals = @import("approvals/api.zig").Mixin(Self);
        const h_workflow = @import("workflow/api.zig").Mixin(Self);
        const h_skills = @import("skills/api.zig").Mixin(Self);

        pub const listProviders = h_providers.listProviders;
        pub const createProvider = h_providers.createProvider;
        pub const updateProvider = h_providers.updateProvider;
        pub const deleteProvider = h_providers.deleteProvider;
        pub const checkProvider = h_providers.checkProvider;

        pub const listSessions = h_chat.listSessions;
        pub const createSession = h_chat.createSession;
        pub const listMessages = h_chat.listMessages;
        pub const chat = h_chat.chat;
        pub const appChat = h_chat.appChat;
        pub const deleteSession = h_chat.deleteSession;

        pub const listApprovals = h_approvals.listApprovals;
        pub const approveApproval = h_approvals.approveApproval;
        pub const rejectApproval = h_approvals.rejectApproval;
        pub const listRuns = h_approvals.listRuns;
        pub const metrics = h_approvals.metrics;

        pub const runWorkflow = h_workflow.runWorkflow;

        pub const skills = h_skills.skills;
    };
}
