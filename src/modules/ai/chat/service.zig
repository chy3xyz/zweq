//! chat 子域服务 — agentic chat / 短超时 chat / C 端纯聊天（拆分自原 AiService，正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const ai = zigmodu.ai;

const host = @import("../../../ai_service.zig");
const AiService = host.AiService;
const ChatOutcome = host.ChatOutcome;
const ChatOpts = host.ChatOpts;
const PERM_ADMIN = host.PERM_ADMIN;
const usageDelta = host.usageDelta;

// ── Chat ───────────────────────────────────────────────────────────────

pub fn chat(
    self: *AiService,
    allocator: std.mem.Allocator,
    session_id: i64,
    user_id: i64,
    tenant_id: i64,
    prompt: []const u8,
) !ChatOutcome {
    return self.chatEx(allocator, session_id, user_id, tenant_id, prompt, .{});
}

/// `chat` 的可选项版本。`opts.short_timeout` 供微信被动回复等短窗口
/// 链路使用（4s 超时，见 `REPLY_TIMEOUT_MS`），避免拖过微信 ~5s 被动
/// 回复窗导致重推。
pub fn chatEx(
    self: *AiService,
    allocator: std.mem.Allocator,
    session_id: i64,
    user_id: i64,
    tenant_id: i64,
    prompt: []const u8,
    opts: ChatOpts,
) !ChatOutcome {
    const now = zigmodu.time.wallClockSeconds(self.io);
    const used = try self.store.runCountForUser(user_id, now - 24 * 3600);
    if (used >= self.cfg.daily_run_limit) return error.QuotaExceeded;

    if (!self.bulkhead.tryAcquire()) return error.AiBusy;
    defer self.bulkhead.release();

    var permissions: []const []const u8 = &.{};
    if (try self.refs.user_store.getUserById(user_id)) |row| {
        // 用户行由 user store 分配器分配，与请求 arena 不同源。
        defer row.free(self.refs.user_store.allocator);
        if (row.admin) permissions = &.{PERM_ADMIN};
    }

    const resolved = (try self.resolveProvider(allocator)) orelse return error.NoAiProvider;
    defer {
        // 三者归属不同：provider 行归 store（见 resolveProvider 的转移说明），
        // keys_json/key 由本函数用传入的 arena 分配 → 各自用拥有者释放。
        resolved.row.free(self.store.allocator);
        allocator.free(resolved.keys_json);
        allocator.free(resolved.key);
    }

    var provider = ai.AiProvider{
        .allocator = allocator,
        .http = if (opts.short_timeout) &self.http_short else &self.http,
        .endpoint = resolved.row.endpoint,
        .api_key = resolved.key,
        .model = resolved.model,
    };

    var budget = ai.Budget.init(4000);
    // zmodu 0.44.0：ai.Agent.run 对「非 null 且 <= 0」的 user_id/tenant_id 返回
    // UserRequired/TenantRequired（此前 0 当「无身份」用）。微信自动回复没有登录用户
    // （user_id=0）→ 必须显式传 null，保持旧的无身份语义。
    var skill_ctx = ai.SkillContext{
        .allocator = allocator,
        .tenant_id = if (tenant_id > 0) tenant_id else null,
        .user_id = if (user_id > 0) user_id else null,
        .run_id = try std.fmt.allocPrint(allocator, "{d}", .{session_id}),
        .userdata = &self.refs,
        .permissions = permissions,
    };
    defer allocator.free(skill_ctx.run_id.?);

    const start_metrics = self.currentAgentMetrics();
    const agent_stats_before = start_metrics.toStats();

    // zmodu 0.44.0：显式能力守卫（`zmodu ai audit` 的 ai-unbounded-agent 规则）。
    // 只允许 allowlist 里的这 5 个内置工具；其余（含未来新增的）默认拒绝。工具的 action
    // 已准确标注：4 个只读 = .read，zweq_notify_send 只建审批申请 = .propose，均非 execute。
    var guard = ai.Guard.init(.{
        .allow = &.{ "zweq_user_search", "zweq_task_stats", "zweq_audit_search", "zweq_tenant_list", "zweq_notify_send" },
    });

    var agent = ai.Agent{
        .provider = &provider,
        .registry = &self.registry,
        .allowlist = &.{ "zweq_user_search", "zweq_task_stats", "zweq_audit_search", "zweq_tenant_list", "zweq_notify_send" },
        .guard = &guard,
        .tool_timeout_ms = self.cfg.tool_timeout_ms,
        .budget = &budget,
        .metrics = start_metrics,
    };

    const RunCtx = struct {
        agent: *ai.Agent,
        allocator: std.mem.Allocator,
        prompt: []const u8,
        skill_ctx: *ai.SkillContext,
        max_steps: usize,
        result: ?ai.AgentResult = null,
        err: ?anyerror = null,
    };
    var run_ctx = RunCtx{
        .agent = &agent,
        .allocator = allocator,
        .prompt = prompt,
        .skill_ctx = &skill_ctx,
        .max_steps = self.cfg.default_max_steps,
    };
    const br = self.breaker.callWithContext(&run_ctx, struct {
        fn op(c: ?*anyopaque) anyerror!void {
            const r: *RunCtx = @ptrCast(@alignCast(c.?)); // audit: ignore b21 — 指针来自同函数栈上的 &run_ctx（同步 breaker 回调），非共享容器
            r.result = r.agent.run(r.allocator, r.prompt, r.skill_ctx, r.max_steps) catch |e| {
                // 不能吞掉：否则 breaker 看到成功、result 为空，最终只剩 AiRunFailed，
                // 真实的 401/超时/解析错误全部丢失。
                r.err = e;
                return;
            };
        }
    }.op);
    var result: ai.AgentResult = undefined;
    switch (br) {
        .circuit_open => return error.AiCircuitOpen,
        .failure => |e| {
            const f_stats = agent.metrics.toStats();
            const f_prov = provider.metrics.toStats();
            const fd = usageDelta(agent_stats_before, f_stats);
            self.addAgentMetrics(fd);
            _ = self.store.createRun(session_id, user_id, tenant_id, "chat", prompt, "", @intCast(f_prov.total_prompt_tokens), @intCast(f_prov.total_completion_tokens), @intCast(fd.steps), @intCast(fd.tool_calls), @intCast(fd.tool_errors), "error", @errorName(e), now) catch |err| {
                // 失败 run 的落库失败不能顶替原始错误 e（仍要返回 e），只留痕。
                std.log.err("ai: 失败 run 记录写入失败 session={d} user={d} err={s}", .{ session_id, user_id, @errorName(err) });
            };
            return e;
        },
        .success => {
            if (run_ctx.err) |e| {
                // 超时是微信被动回复等短窗口链路的预期分支（测试会断言优雅回退），
                // 用 warn 留痕；其余错误才是真正的 error。
                if (e == error.Timeout) {
                    std.log.warn("[ai] agent run timeout session={d} user={d}", .{ session_id, user_id });
                } else {
                    std.log.err("[ai] agent run failed session={d} user={d}: {s}", .{ session_id, user_id, @errorName(e) });
                }
                return e;
            }
            result = run_ctx.result orelse return error.AiRunFailed;
        },
    }
    defer result.deinit(allocator);

    const d = usageDelta(agent_stats_before, agent.metrics.toStats());
    self.addAgentMetrics(d);
    const provider_stats = provider.metrics.toStats();
    const status: []const u8 = if (result.budget_exhausted) "budget" else "ok";
    _ = try self.store.createRun(session_id, user_id, tenant_id, "chat", prompt, result.model, @intCast(provider_stats.total_prompt_tokens), @intCast(provider_stats.total_completion_tokens), @intCast(d.steps), @intCast(d.tool_calls), @intCast(d.tool_errors), status, "", now);
    const answer = try allocator.dupe(u8, result.answer);
    const reasoning = try allocator.dupe(u8, result.reasoning);
    return .{ .answer = answer, .reasoning = reasoning, .budget_exhausted = result.budget_exhausted };
}

/// C 端纯聊天：不经过 Agent / 工具，直接走 Provider 的非流式 chat。
///
/// 两个原因：
/// 1. 后台技能名会作为 tools 发给 Provider；C 端没有平台权限，不应触发管理工具。
/// 2. 部分 Provider 的 SSE 在 HTTPS 流式路径下解析不稳定，非流式更稳。
pub fn simpleChat(
    self: *AiService,
    allocator: std.mem.Allocator,
    tenant_id: i64,
    content: []const u8,
) !ChatOutcome {
    const now = zigmodu.time.wallClockSeconds(self.io);
    const used = try self.store.runCountForUser(0, now - 24 * 3600);
    if (used >= self.cfg.daily_run_limit) return error.QuotaExceeded;
    if (!self.bulkhead.tryAcquire()) return error.AiBusy;
    defer self.bulkhead.release();

    const resolved = (try self.resolveProvider(allocator)) orelse return error.NoAiProvider;
    defer {
        resolved.row.free(self.store.allocator);
        allocator.free(resolved.keys_json);
        allocator.free(resolved.key);
    }

    var provider = ai.AiProvider{
        .allocator = allocator,
        .http = &self.http,
        .endpoint = resolved.row.endpoint,
        .api_key = resolved.key,
        .model = resolved.model,
    };

    const messages = [_]ai.AiProvider.ChatMsg{
        .{ .role = "system", .content = "你是 ZWEQ 商城的智能购物助手。请用中文简洁回答（不超过300字），必要时引导用户去商品、订单、签到、领券或会员中心页面。" },
        .{ .role = "user", .content = content },
    };
    var resp = provider.chat(&messages) catch |err| {
        std.log.err("[ai] simple chat provider failed: {s}", .{@errorName(err)});
        return err;
    };
    defer provider.freeResponse(&resp);

    _ = self.store.createRun(0, 0, tenant_id, "chat", content, resp.model, @intCast(resp.prompt_tokens), @intCast(resp.completion_tokens), 0, 0, 0, "ok", "", now) catch |err| {
        std.log.err("[ai] simple chat run record failed: {s}", .{@errorName(err)});
    };

    const answer = try allocator.dupe(u8, resp.content);
    errdefer allocator.free(answer);
    const reasoning = try allocator.dupe(u8, resp.reasoning_content);
    errdefer allocator.free(reasoning);
    return .{ .answer = answer, .reasoning = reasoning, .budget_exhausted = false };
}
