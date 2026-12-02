//! ZigModu module `payment` — recharge orders, wallet, withdraws.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "payment",
    .description = "recharge orders, member wallet, withdraws",
    .dependencies = &.{ "audit", "setting", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
