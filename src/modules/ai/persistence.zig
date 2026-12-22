//! ai persistence — compatibility facade：正身已移到 composition root（src/ai_persistence.zig，
//! zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（ai.persistence.* / AiStore 方法）不变。
const impl = @import("../../ai_persistence.zig");

pub const infos = impl.infos;
pub const Client = impl.Client;
pub const ProviderInfo = impl.ProviderInfo;
pub const SessionInfo = impl.SessionInfo;
pub const MessageInfo = impl.MessageInfo;
pub const ApprovalInfo = impl.ApprovalInfo;
pub const RunInfo = impl.RunInfo;
pub const provider_infos = impl.provider_infos;
pub const session_infos = impl.session_infos;
pub const message_infos = impl.message_infos;
pub const approval_infos = impl.approval_infos;
pub const run_infos = impl.run_infos;
pub const ProviderRow = impl.ProviderRow;
pub const SessionRow = impl.SessionRow;
pub const MessageRow = impl.MessageRow;
pub const ApprovalRow = impl.ApprovalRow;
pub const RunRow = impl.RunRow;
pub const ProviderListResult = impl.ProviderListResult;
pub const SessionListResult = impl.SessionListResult;
pub const MessageListResult = impl.MessageListResult;
pub const ApprovalListResult = impl.ApprovalListResult;
pub const RunListResult = impl.RunListResult;
pub const QuotaAgg = impl.QuotaAgg;
pub const ResolvedProvider = impl.ResolvedProvider;
pub const AiStore = impl.AiStore;
