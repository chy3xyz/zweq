//! chat 子域 API — 会话 / 消息 / chat / C 端匿名 chat（拆分自原 AiApi，处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const service = @import("../../../ai_service.zig");
const db_error = @import("../../../middleware_db_error.zig");

const SessionDto = struct {
    id: i64,
    title: []const u8,
    created_at: i64,
    updated_at: i64,
};

fn toSessionDto(row: service.SessionRow) SessionDto {
    return .{ .id = row.id, .title = row.title, .created_at = row.created_at, .updated_at = row.updated_at };
}

const MessageDto = struct {
    id: i64,
    role: []const u8,
    content: []const u8,
    reasoning_content: []const u8,
    created_at: i64,
};

fn toMessageDto(row: service.MessageRow) MessageDto {
    return .{ .id = row.id, .role = row.role, .content = row.content, .reasoning_content = row.reasoning_content, .created_at = row.created_at };
}

const CreateSessionReq = struct {
    title: []const u8 = "",
};

const ChatReq = struct {
    content: []const u8,
};

/// C 端 AI 助手请求体（无 session，匿名 user_id=0）。
const AppChatReq = struct {
    content: []const u8,
};

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const authUid = ApiT.authUid;

        // ── Sessions & Chat ──

        pub fn listSessions(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const uid = authUid(ctx) orelse return;
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.store.listSessions(uid, params.page, params.page_size) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            // 行与数组由 `AiStore.dupSession`/`listSessions` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer result.free(self.svc.store.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, SessionDto, toSessionDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn createSession(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const uid = authUid(ctx) orelse return;
            const tenant_id = mw.authTenantIdOrDefault(ctx, 1);
            const req = ctx.bindJson(CreateSessionReq) catch CreateSessionReq{};
            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            const title = if (req.title.len > 0) req.title else "新对话";
            const id = self.svc.store.createSession(uid, tenant_id, title, now) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            try ctx.okValue(.{ .id = id });
        }

        pub fn listMessages(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const uid = authUid(ctx) orelse return;
            const sid = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Session ID");
                return;
            };
            const sess_opt = self.svc.store.getSession(sid, uid) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            const sess = sess_opt orelse {
                try ctx.sendErrorResponse(404, 404, "Session 不存在");
                return;
            };
            // 行由 `AiStore.dupSession` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer sess.free(self.svc.store.allocator);

            var result = self.svc.store.listMessages(sid) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            // 行与数组由 `AiStore.dupMessage`/`listMessages` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer result.free(self.svc.store.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, MessageDto, toMessageDto);
            try ctx.okValue(.{ .list = dtos, .total = result.total });
        }

        pub fn chat(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const uid = authUid(ctx) orelse return;
            const sid = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Session ID");
                return;
            };
            const session_opt = self.svc.store.getSession(sid, uid) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            const session = session_opt orelse {
                try ctx.sendErrorResponse(404, 404, "Session 不存在");
                return;
            };
            // 行由 `AiStore.dupSession` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer session.free(self.svc.store.allocator);

            const req = ctx.bindJson(ChatReq) catch {
                try ctx.sendErrorResponse(400, 400, "无效的请求 JSON");
                return;
            };
            const content = std.mem.trim(u8, req.content, " \t\r\n");
            if (content.len == 0) {
                try ctx.sendErrorResponse(400, 400, "消息内容不能为空");
                return;
            }

            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            _ = self.svc.store.addMessage(sid, "user", content, "", now) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };

            var outcome = self.svc.chat(ctx.allocator, sid, uid, session.tenant_id, content) catch |err| switch (err) {
                error.NoAiProvider => {
                    try ctx.sendErrorResponse(503, 503, "未配置可用的 AI Provider");
                    return;
                },
                error.QuotaExceeded => {
                    try ctx.sendErrorResponse(429, 429, "今日 AI 调用次数已达上限");
                    return;
                },
                error.AiCircuitOpen => {
                    try ctx.sendErrorResponse(503, 503, "AI 服务暂不可用(熔断保护中)");
                    return;
                },
                else => {
                    std.log.err("internal error: {s}", .{@errorName(err)});
                    try db_error.sendDbError(ctx, err);
                    return;
                },
            };
            defer outcome.free(ctx.allocator);

            // 应答已生成，不能因落库失败丢弃它；但历史缺失/会话时间不同步必须留痕。
            _ = self.svc.store.addMessage(sid, "assistant", outcome.answer, outcome.reasoning, now) catch |err| {
                std.log.err("[ai] 助手回复写入失败 session={d}: {s}", .{ sid, @errorName(err) });
            };
            _ = self.svc.store.touchSession(sid, now) catch |err| {
                std.log.err("[ai] 会话时间更新失败 session={d}: {s}", .{ sid, @errorName(err) });
            };
            try ctx.okValue(.{
                .answer = outcome.answer,
                .reasoning_content = outcome.reasoning,
                .budget_exhausted = outcome.budget_exhausted,
            });
        }

        /// C 端无 session 聊天：把用户输入交给 AiService（与后台 Chat / 微信自动回复同一引擎），
        /// 只返回 answer，不创建 session/message，避免匿名用户把聊天历史写进后台会话。
        pub fn appChat(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const req = ctx.bindJson(AppChatReq) catch {
                try ctx.sendErrorResponse(400, 400, "无效的请求 JSON");
                return;
            };
            const content = std.mem.trim(u8, req.content, " \t\r\n");
            if (content.len == 0) {
                try ctx.sendErrorResponse(400, 400, "消息内容不能为空");
                return;
            }
            if (content.len > 2000) {
                try ctx.sendErrorResponse(400, 400, "消息过长（最多 2000 字）");
                return;
            }

            // 单租户默认 tenant=1；C 端走无工具 pure chat，不触发后台管理技能。
            var outcome = self.svc.simpleChat(ctx.allocator, 1, content) catch |err| {
                switch (err) {
                    error.NoAiProvider => try ctx.sendErrorResponse(503, 503, "未配置可用的 AI Provider"),
                    error.QuotaExceeded => try ctx.sendErrorResponse(429, 429, "今日 AI 调用次数已达上限"),
                    error.AiCircuitOpen => try ctx.sendErrorResponse(503, 503, "AI 服务暂不可用(熔断保护中)"),
                    error.AiBusy => try ctx.sendErrorResponse(503, 503, "AI 服务繁忙，请稍后再试"),
                    error.MissingKeySecret => try ctx.sendErrorResponse(503, 503, "站点未配置 AI 密钥主控密钥 (ZWEQ_AI_KEY_SECRET)"),
                    error.AuthenticationFailed, error.InvalidCipher => try ctx.sendErrorResponse(503, 503, "AI Provider 密钥解密失败，请检查 ZWEQ_AI_KEY_SECRET 与保存时是否一致"),
                    error.EmptyApiKeys => try ctx.sendErrorResponse(503, 503, "AI Provider 未配置 API Key"),
                    else => {
                        std.log.err("[ai] app chat failed: {s}", .{@errorName(err)});
                        try ctx.sendErrorResponse(502, 502, "AI 引擎调用失败，请稍后再试");
                    },
                }
                return;
            };
            defer outcome.free(ctx.allocator);

            try ctx.okValue(.{
                .answer = outcome.answer,
                .reasoning_content = outcome.reasoning,
                .budget_exhausted = outcome.budget_exhausted,
            });
        }

        pub fn deleteSession(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            const uid = authUid(ctx) orelse return;
            const sid = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Session ID");
                return;
            };
            _ = self.svc.store.deleteSession(sid, uid) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            try ctx.ok("null");
        }
    };
}
