//! App API — 租户级热插拔 App 的注册 / 套餐 / 订阅 / 凭证。
//! 宿主 AppsApi：字段 / 路由表 / 构造与注入；handler 按资源组混入（api_<group>.zig）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware/auth.zig");
const audit_svc = @import("../audit/service.zig");
const manifest_mod = @import("../app_platform/manifest.zig");
const url_guard = @import("../../http/url_guard.zig");
const payment_service = @import("../payment/service.zig");
const setting_store_mod = @import("../setting/persistence.zig");
const permission_seed = @import("../permission/seed.zig");
const permission_persist = @import("../permission/persistence.zig");
const service = @import("../app_platform/service.zig");
const market_dto = @import("../app_platform/market_dto.zig");
const api_dto = @import("../app_platform/api_dto.zig");

pub fn AppsApi(comptime Service: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        default_tenant_id: i64,
        /// sidecar 进程托管（可选）：不注入 → start/stop/runtime 返回 503。
        supervisor: ?*@import("supervisor.zig").Supervisor = null,
        audit: ?*audit_svc.AuditService = null,
        payment: ?*payment_service.PaymentService = null,
        settings: ?*setting_store_mod.SettingStore = null,
        /// App base_url 是否允许字面内网/回环地址（本机 sidecar 需要 true；默认 false 防 SSRF）。
        allow_private_base_url: bool = false,
        /// 权限表（可选）：注册 App 时把 manifest.permissions 补种进 RBAC 并绑 founder/admin。
        role_store: ?*permission_persist.RoleStore = null,

        pub const module_name = "apps";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;
        /// AppsApi 的 comptime Service 参数（供 handler mixin 引用 Service.Xxx）。
        pub const ServiceType = Service;

        const api_routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "apps", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps", .handler = http.wrapHandler(Self, register), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/install", .handler = http.wrapHandler(Self, install), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "app-market", .handler = http.wrapHandler(Self, marketList), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market", .handler = http.wrapHandler(Self, marketPublish), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "app-market/{slug}", .handler = http.wrapHandler(Self, marketDetail), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/rate", .handler = http.wrapHandler(Self, marketRate), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/package", .handler = http.wrapHandler(Self, marketUploadPackage), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/install", .handler = http.wrapHandler(Self, marketInstall), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/status", .handler = http.wrapHandler(Self, marketStatus), .meta = .{ .permission = "apps:write" } },
            .{ .method = .DELETE, .path = "app-market/{slug}/rate", .handler = http.wrapHandler(Self, marketRateDelete), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/ratings/{id}/reply", .handler = http.wrapHandler(Self, marketRatingReply), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/ratings/{id}/hidden", .handler = http.wrapHandler(Self, marketRatingHidden), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/upgrade", .handler = http.wrapHandler(Self, upgrade), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}", .handler = http.wrapHandler(Self, detail), .meta = .{ .permission = "apps:read" } },
            .{ .method = .PUT, .path = "apps/{slug}", .handler = http.wrapHandler(Self, register), .meta = .{ .permission = "apps:write" } },
            .{ .method = .DELETE, .path = "apps/{slug}", .handler = http.wrapHandler(Self, remove), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/status", .handler = http.wrapHandler(Self, setStatus), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/plans", .handler = http.wrapHandler(Self, listPlans), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/plans", .handler = http.wrapHandler(Self, upsertPlan), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/subscribe", .handler = http.wrapHandler(Self, subscribe), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/trial", .handler = http.wrapHandler(Self, trial), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/cancel", .handler = http.wrapHandler(Self, cancel), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/subscription", .handler = http.wrapHandler(Self, subscription), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/receipts", .handler = http.wrapHandler(Self, receipts), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/start", .handler = http.wrapHandler(Self, startSidecar), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/stop", .handler = http.wrapHandler(Self, stopSidecar), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/runtime", .handler = http.wrapHandler(Self, runtime), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/config", .handler = http.wrapHandler(Self, getConfig), .meta = .{ .permission = "apps:read" } },
            .{ .method = .PUT, .path = "apps/{slug}/config", .handler = http.wrapHandler(Self, setConfig), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/health", .handler = http.wrapHandler(Self, health), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/modules", .handler = http.wrapHandler(Self, listAppModules), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/modules/{module}", .handler = http.wrapHandler(Self, setAppModule), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/preflight", .handler = http.wrapHandler(Self, preflight), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/subscribe/v3", .handler = http.wrapHandler(Self, subscribeV3), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/orders/{order_no}/complete", .handler = http.wrapHandler(Self, completeOrder), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/orders/{order_no}/close", .handler = http.wrapHandler(Self, closeOrder), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/orders", .handler = http.wrapHandler(Self, listOrders), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/webview", .handler = http.wrapHandler(Self, webview), .meta = .{ .auth = .optional } },
            .{ .method = .GET, .path = "app-webviews", .handler = http.wrapHandler(Self, webviewList), .meta = .{ .auth = .optional } },
            .{ .method = .GET, .path = "apps/{slug}/logs", .handler = http.wrapHandler(Self, logs), .meta = .{ .permission = "apps:read" } },
        };
        pub const routes: []const http.RouteSpec(Self) = api_routes ++ @import("bridge.zig").Bridge(Self).routes ++ @import("outbox_api.zig").OutboxApi(Self).routes;
        pub fn init(svc: *Service, default_tenant_id: i64) Self {
            return .{ .svc = svc, .default_tenant_id = default_tenant_id };
        }

        pub fn withSupervisor(self: *Self, sup: *@import("supervisor.zig").Supervisor) void {
            self.supervisor = sup;
        }

        pub fn withAudit(self: *Self, audit: *audit_svc.AuditService) void {
            self.audit = audit;
        }

        pub fn withPayment(self: *Self, pay: *payment_service.PaymentService, settings: *setting_store_mod.SettingStore) void {
            self.payment = pay;
            self.settings = settings;
        }

        pub fn withBaseUrlPolicy(self: *Self, allow_private: bool) void {
            self.allow_private_base_url = allow_private;
        }

        pub fn withPermissionStore(self: *Self, store: *permission_persist.RoleStore) void {
            self.role_store = store;
        }

        // ── 处理函数按资源组混入（正文见 api_<group>.zig）──────────
        const h_shared = @import("../app_platform/api_shared.zig").Mixin(Self);
        const h_apps = @import("../app_platform/api_apps.zig").Mixin(Self);
        const h_market = @import("../app_platform/api_market.zig").Mixin(Self);
        const h_modules = @import("../app_platform/api_modules.zig").Mixin(Self);
        const h_plans = @import("../app_platform/api_plans.zig").Mixin(Self);
        const h_runtime = @import("api_runtime.zig").Mixin(Self);
        const h_orders = @import("../app_platform/api_orders.zig").Mixin(Self);

        pub const auditDo = h_shared.auditDo;
        pub const tenantScope = h_shared.tenantScope;
        pub const slugOf = h_shared.slugOf;
        pub const sendErr = h_shared.sendErr;

        pub const list = h_apps.list;
        pub const install = h_apps.install;
        pub const upgrade = h_apps.upgrade;
        pub const register = h_apps.register;
        pub const detail = h_apps.detail;
        pub const remove = h_apps.remove;
        pub const setStatus = h_apps.setStatus;

        pub const marketList = h_market.marketList;
        pub const marketDetail = h_market.marketDetail;
        pub const marketPublish = h_market.marketPublish;
        pub const marketRate = h_market.marketRate;
        pub const marketUploadPackage = h_market.marketUploadPackage;
        pub const marketInstall = h_market.marketInstall;
        pub const marketStatus = h_market.marketStatus;
        pub const marketRateDelete = h_market.marketRateDelete;
        pub const marketRatingReply = h_market.marketRatingReply;
        pub const marketRatingHidden = h_market.marketRatingHidden;

        pub const listAppModules = h_modules.listAppModules;
        pub const setAppModule = h_modules.setAppModule;

        pub const listPlans = h_plans.listPlans;
        pub const upsertPlan = h_plans.upsertPlan;
        pub const subscribe = h_plans.subscribe;
        pub const trial = h_plans.trial;
        pub const cancel = h_plans.cancel;
        pub const subscription = h_plans.subscription;
        pub const receipts = h_plans.receipts;

        pub const startSidecar = h_runtime.startSidecar;
        pub const stopSidecar = h_runtime.stopSidecar;
        pub const runtime = h_runtime.runtime;
        pub const getConfig = h_runtime.getConfig;
        pub const setConfig = h_runtime.setConfig;
        pub const isSecretSetting = h_runtime.isSecretSetting;
        pub const preflight = h_runtime.preflight;
        pub const health = h_runtime.health;
        pub const webview = h_runtime.webview;
        pub const webviewList = h_runtime.webviewList;
        pub const logs = h_runtime.logs;

        pub const subscribeV3 = h_orders.subscribeV3;
        pub const completeOrder = h_orders.completeOrder;
        pub const closeOrder = h_orders.closeOrder;
        pub const listOrders = h_orders.listOrders;
        pub const orderDto = h_orders.orderDto;
        pub const readPayConfig = h_orders.readPayConfig;
    };
}
