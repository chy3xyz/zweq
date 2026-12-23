//! ZigModu module `app_platform` — 商业平台层：热插拔 App 注册表 + 套餐 + 订阅 + 市场 + 安装包。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_platform",
    .description = "app commercial platform: registry + plans + subscription + market + install packages",
    .dependencies = &.{ "payment", "permission", "task" }, // audit / setting 经 ApiT 注入，模块内不直接 import
    .allowed_dependencies = &.{ "payment", "permission", "task" },
    // 事件契约（zmodu verify 的 event-undeclared 检查）：HostEvent 由本模块发布
    // （AppsService.emitHostEvent → bus.publish）并订阅（event_hub.attach → bus.subscribe）；
    // bus 取得点 `app.eventBus(HostEvent)` 在 kernel/event_hub.zig::acquireBus。
    .publishes = &.{"HostEvent"},
    .listens = &.{"HostEvent"},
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
            // 命名接口（NamedInterface）：每个消费者只允许 import 明列的最小 kernel 文件集（比整域 public 更窄）。
            // 注：zmodu 0.43.22 的 domainFilePublic 会在命中 allowed 的首个接口上直接返回，故每条 edge 只放 1 个接口。
            .interfaces = &.{
                .{ .name = "kernel.apps_surface", .files = &.{ "service.zig", "manifest.zig", "api_dto.zig" } },
                .{ .name = "kernel.market_surface", .files = &.{ "manifest.zig", "market_dto.zig" } },
                .{ .name = "kernel.plans_surface", .files = &.{ "service.zig", "api_dto.zig" } },
                .{ .name = "kernel.orders_surface", .files = &.{"service.zig"} },
                .{ .name = "kernel.modules_surface", .files = &.{"manifest.zig"} },
            },
        },
        .{ .name = "apps", .path = "apps", .public = &.{"api_apps.zig"}, .allowed = &.{"kernel.apps_surface"} },
        .{ .name = "market", .path = "market", .public = &.{"api_market.zig"}, .allowed = &.{"kernel.market_surface"} },
        .{ .name = "plans", .path = "plans", .public = &.{"api_plans.zig"}, .allowed = &.{"kernel.plans_surface"} },
        .{ .name = "orders", .path = "orders", .public = &.{"api_orders.zig"}, .allowed = &.{"kernel.orders_surface"} },
        .{ .name = "modules", .path = "modules", .public = &.{"api_modules.zig"}, .allowed = &.{"kernel.modules_surface"} },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
