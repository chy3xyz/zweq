//! ZigModu module `app_platform` — 商业平台层：热插拔 App 注册表 + 套餐 + 订阅 + 市场 + 安装包。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_platform",
    .description = "app commercial platform: registry + plans + subscription + market + install packages",
    .dependencies = &.{ "audit", "payment", "permission", "task" }, // setting: API 通过 ApiT.settings 字段注入，模块内不再直接 import
    .is_internal = false,
    // 公开面：默认 3 个 + app_runtime 共享的 manifest / event_hub / API mixin 文件。
    .public = &.{
        "service.zig",
        "api.zig",
        "model.zig",
        "manifest.zig",
        "event_hub.zig",
        "api_shared.zig",
        "api_apps.zig",
        "api_market.zig",
        "api_modules.zig",
        "api_plans.zig",
        "api_orders.zig",
    },
};

pub fn init() !void {}
pub fn deinit() void {}
