//! ZigModu module `coupon` — 优惠券。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "coupon",
    .description = "优惠券（模板/领券/核销）",
    .dependencies = &.{ "audit", "message", "module", "user" },
    .allowed_dependencies = &.{ "audit", "message", "module", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
