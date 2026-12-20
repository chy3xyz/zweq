//! ZigModu module `app_platform` — 商业平台层：热插拔 App 注册表 + 套餐 + 订阅 + 市场 + 安装包。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_platform",
    .description = "app commercial platform: registry + plans + subscription + market + install packages",
    .dependencies = &.{ "audit", "payment", "setting", "permission", "task" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
