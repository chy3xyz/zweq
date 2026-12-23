//! ZigModu module `member_card` — 会员卡。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "member_card",
    .description = "会员卡（卡等级 + 积分账户）",
    .dependencies = &.{ "audit", "message", "user" },
    .allowed_dependencies = &.{ "audit", "message", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
