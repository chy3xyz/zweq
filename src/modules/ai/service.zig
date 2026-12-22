//! ai service — compatibility facade：正身已移到 composition root（src/ai_service.zig，
//! zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（ai.service.* / ai/root.zig）不变。
const impl = @import("../../ai_service.zig");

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
pub const ResolvedProvider = impl.ResolvedProvider;
pub const PERM_ADMIN = impl.PERM_ADMIN;
pub const AiConfig = impl.AiConfig;
pub const SkillsRefs = impl.SkillsRefs;
pub const ChatOutcome = impl.ChatOutcome;
pub const UsageDelta = impl.UsageDelta;
pub const usageDelta = impl.usageDelta;
pub const REPLY_TIMEOUT_MS = impl.REPLY_TIMEOUT_MS;
pub const ChatOpts = impl.ChatOpts;
pub const AiService = impl.AiService;
