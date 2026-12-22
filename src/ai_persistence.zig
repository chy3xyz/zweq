//! AI persistence 聚合出口 —— schema graph、Client 与按域拆分的 AiStore 操作。
//!
//! zmodu 0.43.21：子域不能 import 组合层；共享内核放在 composition root（src/ 顶层）。
//! 按域拆分布局（方法逐字搬运，零行为变更）：
//!   providers/persistence.zig   Provider CRUD
//!   chat/persistence.zig        会话 / 消息读写
//!   approvals/persistence.zig   人工审批 + run 审计 / 配额
//!   <domain>/model.zig          zent schema + Row / ListResult 类型
//! 本文件保持上层引用面稳定：persistence.Xxx 行类型与 AiStore.init 签名不变，
//! 方法仍以 store.xxx 直接调用。

const std = @import("std");
const zent = @import("zent");
const schema = @import("schema.zig");
const providers_model = @import("modules/ai/providers/model.zig");
const chat_model = @import("modules/ai/chat/model.zig");
const approvals_model = @import("modules/ai/approvals/model.zig");

const graph = zent.codegen.graph.buildGraph(&.{
    providers_model.AiProvider,
    chat_model.AiSession,
    chat_model.AiMessage,
    approvals_model.AiApproval,
    approvals_model.AiRun,
});
pub const infos = graph.types;
pub const Client = schema.Client;

pub const ProviderInfo = infos[0];
pub const SessionInfo = infos[1];
pub const MessageInfo = infos[2];
pub const ApprovalInfo = infos[3];
pub const RunInfo = infos[4];

// 单表图,用于逐表迁移(zent migrate 的 comptime 有每调用分支配额)。
pub const provider_infos = zent.codegen.graph.buildGraph(&.{providers_model.AiProvider}).types;
pub const session_infos = zent.codegen.graph.buildGraph(&.{chat_model.AiSession}).types;
pub const message_infos = zent.codegen.graph.buildGraph(&.{chat_model.AiMessage}).types;
pub const approval_infos = zent.codegen.graph.buildGraph(&.{approvals_model.AiApproval}).types;
pub const run_infos = zent.codegen.graph.buildGraph(&.{approvals_model.AiRun}).types;

// 行类型再导出：调用方 persist.XxxRow 引用保持不变（定义在 <domain>/model.zig）。
pub const ProviderRow = providers_model.ProviderRow;
pub const SessionRow = chat_model.SessionRow;
pub const MessageRow = chat_model.MessageRow;
pub const ApprovalRow = approvals_model.ApprovalRow;
pub const RunRow = approvals_model.RunRow;
pub const ProviderListResult = providers_model.ProviderListResult;
pub const SessionListResult = chat_model.SessionListResult;
pub const MessageListResult = chat_model.MessageListResult;
pub const ApprovalListResult = approvals_model.ApprovalListResult;
pub const RunListResult = approvals_model.RunListResult;
pub const QuotaAgg = approvals_model.QuotaAgg;
pub const ResolvedProvider = providers_model.ResolvedProvider;

/// 聚合门面：allocator / client 字段语义与拆分前一致；实现按域分文件，
/// 方法仍挂在 AiStore 上（store.xxx），调用面不变。
pub const AiStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    // ── providers ──
    const provider_ops = @import("modules/ai/providers/persistence.zig").Ops(@This());
    pub const dupProvider = provider_ops.dupProvider;
    pub const createProvider = provider_ops.createProvider;
    pub const updateProvider = provider_ops.updateProvider;
    pub const listProviders = provider_ops.listProviders;
    pub const getProvider = provider_ops.getProvider;
    pub const getProviderByName = provider_ops.getProviderByName;
    pub const deleteProvider = provider_ops.deleteProvider;

    // ── chat（sessions / messages） ──
    const chat_ops = @import("modules/ai/chat/persistence.zig").Ops(@This());
    pub const dupSession = chat_ops.dupSession;
    pub const dupMessage = chat_ops.dupMessage;
    pub const createSession = chat_ops.createSession;
    pub const listSessions = chat_ops.listSessions;
    pub const getSession = chat_ops.getSession;
    pub const touchSession = chat_ops.touchSession;
    pub const deleteSession = chat_ops.deleteSession;
    pub const addMessage = chat_ops.addMessage;
    pub const listMessages = chat_ops.listMessages;

    // ── approvals / runs ──
    const approval_ops = @import("modules/ai/approvals/persistence.zig").Ops(@This());
    pub const dupApproval = approval_ops.dupApproval;
    pub const dupRun = approval_ops.dupRun;
    pub const createApproval = approval_ops.createApproval;
    pub const listApprovals = approval_ops.listApprovals;
    pub const getApproval = approval_ops.getApproval;
    pub const resolveApproval = approval_ops.resolveApproval;
    pub const createRun = approval_ops.createRun;
    pub const listRuns = approval_ops.listRuns;
    pub const runCountForUser = approval_ops.runCountForUser;
    pub const quotaForUser = approval_ops.quotaForUser;

    pub fn init(allocator: std.mem.Allocator, client: Client) AiStore {
        return .{ .allocator = allocator, .client = client };
    }
};
