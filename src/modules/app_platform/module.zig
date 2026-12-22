//! ZigModu module `app_platform` — 商业平台层：热插拔 App 注册表 + 套餐 + 订阅 + 市场 + 安装包。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_platform",
    .description = "app commercial platform: registry + plans + subscription + market + install packages",
    .dependencies = &.{ "audit", "payment", "permission", "task" }, // setting: API 通过 ApiT.settings 字段注入，模块内不再直接 import
    .is_internal = false,
    // 公开面（module 级，给 app_runtime 等外部模块）：kernel/ 共享内核 + API mixin。
    .public = &.{
        "api.zig",
        "kernel/service.zig",
        "kernel/model.zig",
        "kernel/manifest.zig",
        "kernel/event_hub.zig",
        "kernel/api_shared.zig",
        "apps/api_apps.zig",
        "market/api_market.zig",
        "modules/api_modules.zig",
        "plans/api_plans.zig",
        "orders/api_orders.zig",
    },
    // 子域（zmodu 0.43.21）：5 个 API 能力组 + kernel 共享内核域。
    // API 组只 import kernel 的 public 面（allowed = kernel）；kernel 不 import 任何 API 组。
    .domains = &.{
        .{
            .name = "kernel",
            .path = "kernel",
            .public = &.{ "service.zig", "manifest.zig", "api_dto.zig", "market_dto.zig", "api_shared.zig" },
            .owns = &.{ "App", "AppBridgeIdempotency", "AppConfig", "AppEventOutbox", "AppMarketItem", "AppMarketRating", "AppMigration", "AppModuleState", "AppOrder", "AppPlan", "AppReceipt", "AppSubscription" },
        },
        .{ .name = "apps", .path = "apps", .public = &.{"api_apps.zig"}, .allowed = &.{"kernel"} },
        .{ .name = "market", .path = "market", .public = &.{"api_market.zig"}, .allowed = &.{"kernel"} },
        .{ .name = "plans", .path = "plans", .public = &.{"api_plans.zig"}, .allowed = &.{"kernel"} },
        .{ .name = "orders", .path = "orders", .public = &.{"api_orders.zig"}, .allowed = &.{"kernel"} },
        .{ .name = "modules", .path = "modules", .public = &.{"api_modules.zig"}, .allowed = &.{"kernel"} },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
