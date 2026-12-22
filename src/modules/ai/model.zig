//! ai model — compatibility facade：zent schema 已按子域分到 <domain>/model.zig
//! （providers: AiProvider；chat: AiSession/AiMessage；approvals: AiApproval/AiRun）。
//! 外部 `modules/ai/model.zig` 引用面不变（src/schema.zig 仍按原名聚合）。
const providers = @import("providers/model.zig");
const chat = @import("chat/model.zig");
const approvals = @import("approvals/model.zig");

pub const AiProvider = providers.AiProvider;
pub const AiSession = chat.AiSession;
pub const AiMessage = chat.AiMessage;
pub const AiApproval = approvals.AiApproval;
pub const AiRun = approvals.AiRun;
