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
            // 命名接口（NamedInterface）：按文件粒度收窄 kernel 公开面——消费者 allowed 可列多个接口
            // （zmodu 0.44.0 修复了 domainFilePublic 命中首个接口即 return 的 bug，多接口才真正生效）。
            .interfaces = &.{
                .{ .name = "kernel.service", .files = &.{"service.zig"} },
                .{ .name = "kernel.manifest", .files = &.{"manifest.zig"} },
                .{ .name = "kernel.api_dto", .files = &.{"api_dto.zig"} },
                .{ .name = "kernel.market_dto", .files = &.{"market_dto.zig"} },
            },
        },
        .{ .name = "apps", .path = "apps", .public = &.{"api_apps.zig"}, .allowed = &.{ "kernel.service", "kernel.manifest", "kernel.api_dto" } },
        .{ .name = "market", .path = "market", .public = &.{"api_market.zig"}, .allowed = &.{ "kernel.manifest", "kernel.market_dto" } },
        .{ .name = "plans", .path = "plans", .public = &.{"api_plans.zig"}, .allowed = &.{ "kernel.service", "kernel.api_dto" } },
        .{ .name = "orders", .path = "orders", .public = &.{"api_orders.zig"}, .allowed = &.{"kernel.service"} },
        .{ .name = "modules", .path = "modules", .public = &.{"api_modules.zig"}, .allowed = &.{"kernel.manifest"} },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
