//! AI service 聚合出口 —— `AiService` 宿主与跨域共享的配置 / 类型 / 工具函数。
//!
//! zmodu 0.43.21：子域不能 import 组合层；共享内核放在 composition root（src/ 顶层）。
//! 方法按域分在 <domain>/service.zig（providers / skills / chat / workflow / approvals），
//! 此处按原名桥接；外部 `ai.service.*` / `ai/root.zig` 引用面不变。

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("ai_persistence.zig");

const ai = zigmodu.ai;
const skills_model = @import("modules/ai/skills/model.zig");

pub const ProviderRow = persist.ProviderRow;
pub const SessionRow = persist.SessionRow;
pub const MessageRow = persist.MessageRow;
pub const ApprovalRow = persist.ApprovalRow;
pub const RunRow = persist.RunRow;
pub const ProviderListResult = persist.ProviderListResult;
pub const SessionListResult = persist.SessionListResult;
pub const MessageListResult = persist.MessageListResult;
pub const ApprovalListResult = persist.ApprovalListResult;
pub const RunListResult = persist.RunListResult;
pub const ResolvedProvider = persist.ResolvedProvider;

/// Permission code granted to admin users (checked by skills).
pub const PERM_ADMIN = "admin";

pub const AiConfig = struct {
    /// Master key (ZWEQ_AI_KEY_SECRET) used to encrypt stored API keys.
    key_secret: []const u8,
    /// Max agent runs per user per rolling 24h (quota).
    daily_run_limit: i64 = 100,
    default_max_steps: usize = 5,
    tool_timeout_ms: u64 = 10_000,
};

/// Business-store references injected into skill handlers via `SkillContext.userdata`.
/// 定义在 skills 子域（skills/model.zig）；此处再导出保持 `ai.service.SkillsRefs` 引用面。
pub const SkillsRefs = skills_model.SkillsRefs;

pub const ChatOutcome = struct {
    answer: []u8,
    reasoning: []u8,
    budget_exhausted: bool,

    pub fn free(self: ChatOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.answer);
        allocator.free(self.reasoning);
    }
};

/// 本次 run 的 Agent 用量增量(由前后两次 `AgentMetrics.toStats()` 快照相减)。
pub const UsageDelta = struct {
    runs: usize = 0,
    steps: usize = 0,
    tool_calls: usize = 0,
    tool_errors: usize = 0,
    tool_denied: usize = 0,
    max_steps_hits: usize = 0,
    budget_exhausted: usize = 0,
    canceled: usize = 0,
};

/// 纯函数:本次 run 用量 = 运行后累计快照 − 运行前累计快照
pub fn usageDelta(before: ai.AgentMetrics.Stats, after: ai.AgentMetrics.Stats) UsageDelta {
    return .{
        .runs = after.runs - before.runs,
        .steps = after.steps - before.steps,
        .tool_calls = after.tool_calls - before.tool_calls,
        .tool_errors = after.tool_errors - before.tool_errors,
        .tool_denied = after.tool_denied - before.tool_denied,
        .max_steps_hits = after.max_steps_hits - before.max_steps_hits,
        .budget_exhausted = after.budget_exhausted - before.budget_exhausted,
        .canceled = after.canceled - before.canceled,
    };
}

/// 微信被动回复等短窗口场景的专用短超时（毫秒）。微信被动回复窗约 5s，
/// 默认 30s 超时会把回调 fiber 拖过窗口导致微信重推。
pub const REPLY_TIMEOUT_MS: u64 = 4_000;

/// chat 调用选项。zigmodu HttpClient 的超时在 init 期固化、无法按请求调整，
/// 故短超时通过专用 client 实例（`http_short`）实现，`short_timeout` 只是
/// 选择器。
pub const ChatOpts = struct {
    /// true = 走 4s 短超时 client（微信被动回复链路等短窗口场景）。
    short_timeout: bool = false,
};

/// skills / approvals 共用的 JSON 参数读取工具。
pub fn objString(args: std.json.Value, key: []const u8) ?[]const u8 {
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn objInt(args: std.json.Value, key: []const u8) ?i64 {
    const v = args.object.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

const providers_part = @import("modules/ai/providers/service.zig");
const skills_part = @import("modules/ai/skills/service.zig");
const chat_part = @import("modules/ai/chat/service.zig");
const workflow_part = @import("modules/ai/workflow/service.zig");
const approvals_part = @import("modules/ai/approvals/service.zig");

pub const AiService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.AiStore,
    cfg: AiConfig,
    http: zigmodu.http.HttpClient,
    /// 短超时专用 client（`REPLY_TIMEOUT_MS`），仅供短窗口场景使用。
    http_short: zigmodu.http.HttpClient,
    registry: ai.SkillRegistry,
    agent_metrics: ai.AgentMetrics,
    bulkhead: zigmodu.Bulkhead,
    /// AI provider 熔断:连续失败达到阈值后快速失败,避免拖垮上游。
    breaker: zigmodu.CircuitBreaker,
    refs: SkillsRefs,

    /// 读取当前累计值组装 AgentMetrics 快照
    pub fn currentAgentMetrics(self: *AiService) ai.AgentMetrics {
        const s = self.agent_metrics.toStats();
        return .{
            .runs = .init(s.runs),
            .steps = .init(s.steps),
            .tool_calls = .init(s.tool_calls),
            .tool_errors = .init(s.tool_errors),
            .tool_denied = .init(s.tool_denied),
            .max_steps_hits = .init(s.max_steps_hits),
            .budget_exhausted = .init(s.budget_exhausted),
            .canceled = .init(s.canceled),
        };
    }

    /// 原子累加本次 run 的用量增量。
    pub fn addAgentMetrics(self: *AiService, d: UsageDelta) void {
        _ = self.agent_metrics.runs.fetchAdd(d.runs, .monotonic);
        _ = self.agent_metrics.steps.fetchAdd(d.steps, .monotonic);
        _ = self.agent_metrics.tool_calls.fetchAdd(d.tool_calls, .monotonic);
        _ = self.agent_metrics.tool_errors.fetchAdd(d.tool_errors, .monotonic);
        _ = self.agent_metrics.tool_denied.fetchAdd(d.tool_denied, .monotonic);
        _ = self.agent_metrics.max_steps_hits.fetchAdd(d.max_steps_hits, .monotonic);
        _ = self.agent_metrics.budget_exhausted.fetchAdd(d.budget_exhausted, .monotonic);
        _ = self.agent_metrics.canceled.fetchAdd(d.canceled, .monotonic);
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        store: *persist.AiStore,
        cfg: AiConfig,
        refs: SkillsRefs,
    ) !AiService {
        var self = AiService{
            .allocator = allocator,
            .io = io,
            .store = store,
            .cfg = cfg,
            .http = zigmodu.http.HttpClient.init(allocator, io, 4, 30_000),
            // 短超时 client 不重试：4s 预算应花在单次尝试上，重试会把被动
            // 回复链路的等待放大 max_retries 倍，拖过微信 ~5s 回复窗。
            .http_short = shortHttp(allocator, io),
            .registry = ai.SkillRegistry.init(allocator, io),
            .agent_metrics = .{},
            .bulkhead = try zigmodu.Bulkhead.init(allocator, "ai-chat", 4, 16),
            .breaker = try zigmodu.CircuitBreaker.init(allocator, "ai-provider", .{
                .failure_threshold = 5,
                .success_threshold = 2,
                .timeout_seconds = 60,
                .half_open_max_calls = 2,
            }),
            .refs = refs,
        };
        errdefer self.registry.deinit();
        try self.registerSkills();
        return self;
    }

    pub fn deinit(self: *AiService) void {
        self.registry.deinit();
        self.http.deinit();
        self.http_short.deinit();
        self.bulkhead.deinit();
        self.breaker.deinit();
    }

    // ── 方法按子域分文件（正文见 <domain>/service.zig），此处按原名桥接 ──

    // providers
    pub const encryptKeys = providers_part.encryptKeys;
    pub const decryptKeys = providers_part.decryptKeys;
    pub const resolveProvider = providers_part.resolveProvider;
    pub const checkProvider = providers_part.checkProvider;

    // skills
    pub const registerSkills = skills_part.registerSkills;

    // chat
    pub const chat = chat_part.chat;
    pub const chatEx = chat_part.chatEx;
    pub const simpleChat = chat_part.simpleChat;

    // workflow
    pub const runHealthWorkflow = workflow_part.runHealthWorkflow;

    // approvals / runs
    pub const runCountToday = approvals_part.runCountToday;
    pub const approve = approvals_part.approve;
};

/// 短超时专用 client：4s 读超时 + 不重试（`REPLY_TIMEOUT_MS` 的预算必须
/// 花在单次尝试上，默认 3 次重试会把被动回复链路的等待放大 ~3 倍，拖过
/// 微信 ~5s 回复窗导致重推）。
fn shortHttp(allocator: std.mem.Allocator, io: std.Io) zigmodu.http.HttpClient {
    var c = zigmodu.http.HttpClient.init(allocator, io, 2, REPLY_TIMEOUT_MS);
    c.retry_policy.max_retries = 0;
    return c;
}
