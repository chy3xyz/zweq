//! ZigModu module `app_bff` — H5 mobile BFF (thin routing, no own tables).
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_bff",
    .description = "H5 mobile BFF — account/module entry points",
    .dependencies = &.{ "account", "checkin", "coupon", "distribution", "lucky_draw", "member", "member_card", "module", "payment", "points", "seckill", "user", "vote" },
    .allowed_dependencies = &.{ "account", "checkin", "coupon", "distribution", "lucky_draw", "member", "member_card", "module", "payment", "points", "seckill", "user", "vote" },
    .is_internal = false,
    // 子域（zmodu 0.43.21）：两片 C 端 BFF 路由组本来就互相独立，各一个子域。
    .domains = &.{
        .{ .name = "fan", .path = "fan", .public = &.{"fan_api.zig"} },
        .{ .name = "fan_scene", .path = "fan_scene", .public = &.{"fan_scene_api.zig"} },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
