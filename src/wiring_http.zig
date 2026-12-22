//! wiring/http.zig — HTTP API 装配（原 main.zig 的 HTTP block）。
//!
//! 原样搬运：限流器 registries/limiters、各 API state 的 init、server 配置、
//! 全局中间件链（顺序不变）、Router scope 与全部 mount（顺序不变）、
//! OpenAPI/docs/health/metrics/pay-notify 路由以及静态托管中间件注册。
//!
//! `State` 必须留在 main() 的栈帧：mounted API state、middleware 引用的 slot、
//! router/app_state 都依赖它的稳定地址；`deinit` 按原 defer 的逆序释放。

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const config_mod = @import("config.zig");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");
const access_log_mod = @import("middleware_access_log.zig");
const metrics_mod = @import("middleware_metrics.zig");
const real_ip_mod = @import("middleware_real_ip.zig");
const request_log_mod = @import("middleware_request_log.zig");
const license_mw = @import("middleware_license.zig");
const mw_rate = @import("middleware_rate_limit.zig");
const mw = @import("middleware_auth.zig");
const catalog_permissions = @import("middleware_catalog_permissions.zig");
const envelope_mw = @import("middleware_envelope.zig");
const request_budget = @import("middleware_request_budget.zig");
const db_error = @import("middleware_db_error.zig");
const tracing_mw = @import("middleware_tracing.zig");
const module_gate_mw = @import("middleware_module_gate.zig");
const app_proxy_mw = @import("middleware_app_proxy.zig");
const app_subscription_mw = @import("middleware_app_subscription.zig");
const permission_seed = @import("modules/permission/seed/service.zig");
const mail = @import("services_mail.zig");
const cache_svc = @import("services_cache.zig");
const services = @import("services_wire.zig");
const jobs = @import("jobs.zig");
const scheduled = @import("scheduled.zig");
const user = @import("modules/user/root.zig");
const auth = @import("modules/auth/root.zig");
const task = @import("modules/task/root.zig");
const file = @import("modules/file/root.zig");
const notify = @import("modules/notify/root.zig");
const system = @import("modules/system/root.zig");
const tenant = @import("modules/tenant/root.zig");
const audit = @import("modules/audit/root.zig");
const mail_template = @import("modules/mail_template/root.zig");
const ai = @import("modules/ai/root.zig");
const account = @import("modules/account/root.zig");
const permission = @import("modules/permission/root.zig");
const setting = @import("modules/setting/root.zig");
const rule = @import("modules/rule/root.zig");
const member = @import("modules/member/root.zig");
const message = @import("modules/message/root.zig");
const appmod = @import("modules/module/root.zig");
const payment = @import("modules/payment/root.zig");
const app_bff = @import("modules/app_bff/root.zig");
const cloud = @import("modules/cloud/root.zig");
const material = @import("apps/material/root.zig");
const checkin = @import("apps/checkin/root.zig");
const lucky_draw = @import("apps/lucky_draw/root.zig");
const coupon = @import("apps/coupon/root.zig");
const vote = @import("apps/vote/root.zig");
const seckill = @import("apps/seckill/root.zig");
const member_card = @import("apps/member_card/root.zig");
const distribution = @import("apps/distribution/root.zig");
const shop = @import("apps/shop/root.zig");
const menu = @import("modules/menu/root.zig");
const points = @import("apps/points/root.zig");
const app_platform = @import("modules/app_platform/root.zig");
const app_runtime = @import("modules/app_runtime/root.zig");
const wiring_services = @import("wiring_services.zig");
const wiring_static = @import("wiring_static.zig");

/// C 端(fan)经济接口的 per-openid 限流阈值表（挂载点见下方 fan_limited scope）。
/// 微信出口 IP 集中，per-IP 维度不适用，故按 fan JWT 的 openid(sub) 计数。
/// 阈值均为经验初值（可调）：claim/draw/checkin/vote 为高频轻操作 10 次/分；
/// rush/redeem/withdraw 涉及库存/积分/资金 5 次/分；member-card/open 最重 3 次/分。
/// 窗口默认 60 秒（Redis 固定窗口精确生效；registry 令牌桶仅近似，见 OpenidRule）。
/// 8 个端点全部为 POST，新增非 POST 经济端点时需显式写 method 字段。
const fan_econ_rules = [_]mw_rate.OpenidRule{
    .{ .name = "coupon-claim", .path = "api/v1/app/coupons/{id}/claim", .max = 10 },
    .{ .name = "lucky-draw", .path = "api/v1/app/lucky-draw/draw", .max = 10 },
    .{ .name = "checkin", .path = "api/v1/app/checkin", .max = 10 },
    .{ .name = "vote-ballot", .path = "api/v1/app/votes/{id}/ballot", .max = 10 },
    .{ .name = "seckill-rush", .path = "api/v1/app/seckill/activities/{id}/rush", .max = 5 },
    .{ .name = "points-redeem", .path = "api/v1/app/points/redeem", .max = 5 },
    .{ .name = "distribution-withdraw", .path = "api/v1/app/distribution/withdraw", .max = 5 },
    .{ .name = "member-card-open", .path = "api/v1/app/member-card/open", .max = 3 },
};

pub const State = struct {
    auth_registry: zigmodu.RateLimiterRegistry,
    auth_limiter: mw_rate.PerIpLimiter,
    wx_limiter: zigmodu.RateLimiter,
    user_api: user.api.UserApi(user.service.UserService),
    auth_api: auth.api.AuthApi(user.service.UserService),
    task_api: task.api.TaskApi(task.service.TaskService, user.service.UserService),
    file_api: file.api.FileApi(file.service.FileService, user.service.UserService),
    notify_api: notify.api.NotificationApi(notify.service.NotificationService, user.service.UserService),
    tenant_api: tenant.api.TenantApi(tenant.service.TenantService, user.service.UserService),
    account_api: account.api.AccountApi(account.service.AccountService, user.service.UserService),
    permission_api: permission.api.PermissionApi(permission.service.RoleService, user.service.UserService),
    setting_api: setting.api.SettingApi(setting.service.SettingService, user.service.UserService),
    rule_api: rule.api.RuleApi(rule.service.RuleService, user.service.UserService),
    member_api: member.api.MemberApi(member.service.MemberService, user.service.UserService),
    message_api: message.api.MessageApi(message.service.WechatService, user.service.UserService),
    module_api: appmod.api.ModuleApi(appmod.service.ModuleService, user.service.UserService),
    payment_api: payment.api.PaymentApi(payment.service.PaymentService, user.service.UserService),
    app_bff_api: app_bff.api.AppBffApi(account.service.AccountService, appmod.service.ModuleService, user.service.UserService),
    fan_app_api: app_bff.fan_api.FanAppApi(user.service.UserService, member.persistence.FanStore, points.service.PointsService, coupon.service.CouponService, lucky_draw.service.DrawService, appmod.service.ModuleService, payment.service.PaymentService),
    fan_scene_api: app_bff.fan_scene_api.FanSceneApi(user.service.UserService, checkin.service.CheckinService, vote.service.VoteService, seckill.service.SeckillService, member_card.service.MemberCardService, distribution.service.DistributionService, appmod.service.ModuleService),
    cloud_api: cloud.api.CloudApi(cloud.service.CloudService, user.service.UserService),
    material_api: material.api.MaterialApi(material.service.MaterialService, user.service.UserService),
    checkin_api: checkin.api.CheckinApi(checkin.service.CheckinService, user.service.UserService),
    lucky_draw_api: lucky_draw.api.LuckyDrawApi(lucky_draw.service.DrawService, user.service.UserService),
    coupon_api: coupon.api.CouponApi(coupon.service.CouponService, user.service.UserService),
    vote_api: vote.api.VoteApi(vote.service.VoteService, user.service.UserService),
    seckill_api: seckill.api.SeckillApi(seckill.service.SeckillService, user.service.UserService),
    member_card_api: member_card.api.MemberCardApi(member_card.service.MemberCardService, user.service.UserService),
    distribution_api: distribution.api.DistributionApi(distribution.service.DistributionService, user.service.UserService),
    shop_registry: zigmodu.RateLimiterRegistry,
    shop_limiter: mw_rate.PerIpLimiter,
    apps_registry: zigmodu.RateLimiterRegistry,
    apps_limiter: mw_rate.PerIpLimiter,
    fan_registry: zigmodu.RateLimiterRegistry,
    fan_openid_limiter: mw_rate.PerOpenidLimiter,
    shop_api: shop.api.ShopApi(shop.service.ShopService, user.service.UserService),
    menu_api: menu.api.MenuApi(menu.service.MenuService, user.service.UserService),
    points_api: points.api.PointsApi(points.service.PointsService, user.service.UserService),
    apps_api: app_runtime.api.AppsApi(app_platform.service.AppsService),
    audit_api: audit.api.AuditApi(audit.service.AuditService, user.service.UserService),
    mail_template_api: mail_template.api.MailTemplateApi(mail_template.service.MailTemplateService, user.service.UserService),
    ai_api: ai.api.AiApi(ai.service.AiService, user.service.UserService),
    system_api: system.api.SystemApi(cache_svc.CacheService, task.service.TaskService),
    server: zigmodu.http.Server,
    pp_state: zigmodu.http.ProductionProfileState,
    origins: []const []const u8,
    access_log: access_log_mod.AccessLog,
    metrics: metrics_mod.Metrics,
    tracing: tracing_mw.Tracing,
    slot: zigmodu.http.CatalogSlot,
    app_state: void,
    router: zigmodu.http.Router(void),

    /// 构造 HTTP 侧全部状态并完成中间件链 + 全部路由的注册。`svc_state` 是 main() 里
    /// wiring_services.State 的指针（只读借用）。`extra` 需要：allocator / io / cfg /
    /// kind / module_count / dispatcher / store_env / redis_ptr。
    pub fn init(self: *State, svc_state: *wiring_services.State, extra: anytype) !void {
        const allocator = extra.allocator;
        const io = extra.io;
        const cfg = extra.cfg;
        const kind = extra.kind;
        const module_count = extra.module_count;
        const redis_ptr = extra.redis_ptr;

        // 三个 registry 都按上限建表：键来自 IP / openid（可轮换），无上限即内存增长向量。
        self.auth_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 20, 1, mw_rate.registry_max_keys);
        errdefer self.auth_registry.deinit();
        self.auth_limiter = mw_rate.PerIpLimiter{
            .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &self.auth_registry },
            .max = 20,
            .window_seconds = 60,
            .refill_rate = 1,
            // 认证入口（防爆破等）：后端故障按 fail-closed，宁可短暂不可用也不放行。
            .on_internal_error = .closed,
        };
        // WeChat callback flood guard (global token bucket — WeChat pushes from a
        // shared server pool, so per-IP limiting would misfire on bursts).
        self.wx_limiter = try zigmodu.RateLimiter.init(allocator, "wx-callback", 1000, 20);
        errdefer self.wx_limiter.deinit();

        self.user_api = user.api.UserApi(@TypeOf(svc_state.user_svc)).init(&svc_state.user_svc, svc_state.default_tenant_id, &svc_state.audit_svc);
        self.auth_api = auth.api.AuthApi(@TypeOf(svc_state.user_svc)).init(&svc_state.user_svc, cfg.app_host, &self.auth_limiter, &svc_state.mailer, &svc_state.task_svc, &svc_state.notify_svc, &svc_state.audit_svc, &svc_state.template_svc, svc_state.default_tenant_id);
        self.task_api = task.api.TaskApi(@TypeOf(svc_state.task_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.task_svc, &svc_state.user_svc, &svc_state.audit_svc);
        self.file_api = file.api.FileApi(@TypeOf(svc_state.file_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.file_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.notify_api = notify.api.NotificationApi(@TypeOf(svc_state.notify_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.notify_svc, &svc_state.user_svc);
        self.tenant_api = tenant.api.TenantApi(@TypeOf(svc_state.tenant_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.tenant_svc, &svc_state.user_svc, &svc_state.audit_svc);
        self.account_api = account.api.AccountApi(@TypeOf(svc_state.account_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.account_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.permission_api = permission.api.PermissionApi(@TypeOf(svc_state.role_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.role_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.setting_api = setting.api.SettingApi(@TypeOf(svc_state.setting_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.setting_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.rule_api = rule.api.RuleApi(@TypeOf(svc_state.rule_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.rule_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.member_api = member.api.MemberApi(@TypeOf(svc_state.member_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.member_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.message_api = message.api.MessageApi(@TypeOf(svc_state.wechat_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.wechat_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.module_api = appmod.api.ModuleApi(@TypeOf(svc_state.module_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.module_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.module_api.withApps(&svc_state.apps_svc);
        self.payment_api = payment.api.PaymentApi(@TypeOf(svc_state.payment_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.payment_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id, &svc_state.setting_store);
        self.app_bff_api = app_bff.api.AppBffApi(@TypeOf(svc_state.account_svc), @TypeOf(svc_state.module_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.account_svc, &svc_state.module_svc, &svc_state.user_svc, svc_state.default_tenant_id);
        self.fan_app_api = app_bff.fan_api.FanAppApi(@TypeOf(svc_state.user_svc), @TypeOf(svc_state.fan_store), @TypeOf(svc_state.points_svc), @TypeOf(svc_state.coupon_svc), @TypeOf(svc_state.lucky_draw_svc), @TypeOf(svc_state.module_svc), @TypeOf(svc_state.payment_svc)).init(&svc_state.user_svc, &svc_state.fan_store, &svc_state.points_svc, &svc_state.coupon_svc, &svc_state.lucky_draw_svc, &svc_state.module_svc, &svc_state.payment_svc, svc_state.default_tenant_id);
        self.fan_scene_api = app_bff.fan_scene_api.FanSceneApi(@TypeOf(svc_state.user_svc), @TypeOf(svc_state.checkin_svc), @TypeOf(svc_state.vote_svc), @TypeOf(svc_state.seckill_svc), @TypeOf(svc_state.member_card_svc), @TypeOf(svc_state.distribution_svc), @TypeOf(svc_state.module_svc)).init(&svc_state.user_svc, &svc_state.checkin_svc, &svc_state.vote_svc, &svc_state.seckill_svc, &svc_state.member_card_svc, &svc_state.distribution_svc, &svc_state.module_svc, svc_state.default_tenant_id);
        self.cloud_api = cloud.api.CloudApi(@TypeOf(svc_state.cloud_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.cloud_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.material_api = material.api.MaterialApi(@TypeOf(svc_state.material_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.material_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.checkin_api = checkin.api.CheckinApi(@TypeOf(svc_state.checkin_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.checkin_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.lucky_draw_api = lucky_draw.api.LuckyDrawApi(@TypeOf(svc_state.lucky_draw_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.lucky_draw_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.coupon_api = coupon.api.CouponApi(@TypeOf(svc_state.coupon_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.coupon_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.vote_api = vote.api.VoteApi(@TypeOf(svc_state.vote_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.vote_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.seckill_api = seckill.api.SeckillApi(@TypeOf(svc_state.seckill_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.seckill_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.member_card_api = member_card.api.MemberCardApi(@TypeOf(svc_state.member_card_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.member_card_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.distribution_api = distribution.api.DistributionApi(@TypeOf(svc_state.distribution_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.distribution_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.shop_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 30, 1, mw_rate.registry_max_keys);
        errdefer self.shop_registry.deinit();
        self.shop_limiter = mw_rate.PerIpLimiter{
            .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &self.shop_registry },
            .max = 30,
            .window_seconds = 60,
            .refill_rate = 1,
            // C 端下单属经济接口：后端故障按 fail-open 放行并 log.warn，保可用性。
            .on_internal_error = .open,
        };
        // App 代理限流（per-IP）：app_proxy 是全局中间件（未匹配路由），不走 v1 scope 的 limiter。
        self.apps_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 30, 1, mw_rate.registry_max_keys);
        errdefer self.apps_registry.deinit();
        self.apps_limiter = mw_rate.PerIpLimiter{
            .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &self.apps_registry },
            .max = 120,
            .window_seconds = 60,
            .refill_rate = 2,
            .on_internal_error = .open,
        };
        // C 端 fan 经济接口 per-openid 限流（挂载点见下方 fan_limited scope）。
        // 与 auth/shop 共用 Redis/registry 后端选择；阈值表为文件级 fan_econ_rules。
        self.fan_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 10, 1, mw_rate.registry_max_keys);
        errdefer self.fan_registry.deinit();
        self.fan_openid_limiter = mw_rate.PerOpenidLimiter{
            .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &self.fan_registry },
            .sec = &svc_state.sec,
            .rules = &fan_econ_rules,
        };
        self.shop_api = shop.api.ShopApi(@TypeOf(svc_state.shop_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.shop_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id, &self.shop_limiter, &svc_state.fan_store, &svc_state.setting_store, cfg.shop_order_timeout);
        self.menu_api = menu.api.MenuApi(@TypeOf(svc_state.menu_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.menu_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.points_api = points.api.PointsApi(@TypeOf(svc_state.points_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.points_svc, &svc_state.user_svc, &svc_state.audit_svc, svc_state.default_tenant_id);
        self.apps_api = app_runtime.api.AppsApi(@TypeOf(svc_state.apps_svc)).init(&svc_state.apps_svc, svc_state.default_tenant_id);
        self.apps_api.withSupervisor(&svc_state.apps_supervisor);
        self.apps_api.withAudit(&svc_state.audit_svc);
        self.apps_api.withPayment(&svc_state.payment_svc, &svc_state.setting_store);
        self.apps_api.withBaseUrlPolicy(cfg.apps_allow_private_base_url);
        self.apps_api.withPermissionStore(&svc_state.role_store);
        // G2 App Bridge v2 能力依赖：user.get / member.fan / task.enqueue。
        app_runtime.bridge.setUserService(&svc_state.user_svc);
        app_runtime.bridge.setFanStore(&svc_state.fan_store);
        app_runtime.bridge.setFanLoginIssuer(&svc_state.sec);
        app_runtime.bridge.setTaskService(&svc_state.task_svc);
        // G2 App Bridge v3 只读能力依赖：payment.wallet / coupon.userlist /
        // member_card.view / distribution.get（generic setter，bridge 不 import
        // 这些模块，避免 module 依赖环）。
        app_runtime.bridge.setPaymentService(&svc_state.payment_svc);
        app_runtime.bridge.setCouponService(&svc_state.coupon_svc);
        app_runtime.bridge.setMemberCardService(&svc_state.member_card_svc);
        app_runtime.bridge.setDistributionService(&svc_state.distribution_svc);
        // App sidecar 自动拉起已改由 scheduled job「apps.supervisor」负责（带 cron_locks 领导锁）。
        self.audit_api = audit.api.AuditApi(@TypeOf(svc_state.audit_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.audit_svc, &svc_state.user_svc);
        self.mail_template_api = mail_template.api.MailTemplateApi(@TypeOf(svc_state.template_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.template_svc, &svc_state.user_svc);
        self.ai_api = ai.api.AiApi(@TypeOf(svc_state.ai_svc), @TypeOf(svc_state.user_svc)).init(&svc_state.ai_svc, &svc_state.user_svc);
        self.system_api = system.api.SystemApi(@TypeOf(svc_state.cache), @TypeOf(svc_state.task_svc)).init(
            &svc_state.cache,
            &svc_state.task_svc,
            &svc_state.user_svc,
            &svc_state.store,
            &svc_state.file_store,
            &svc_state.notify_store,
            &svc_state.tenant_store,
            io,
            zigmodu.time.wallClockSeconds(io),
            @tagName(kind),
            cfg.smtp_host.len > 0,
            cfg.mail_console,
            module_count,
        );

        self.server = zigmodu.http.Server.initWithConfig(io, allocator, .{
            .port = cfg.http_port,
            .name = "zweq",
            .max_body_size = cfg.upload_max_bytes + 64 * 1024,
        });
        errdefer self.server.deinit();

        // zmodu productionProfile（harden `production-profile` 建议）：连接背压 + 超时预算。
        // 本仓已有自己的 access-log / metrics / tracing / health 中间件 → 只取连接与超时；
        // profile 的 http 三件套 / prometheus / health / tracing 全关。它无条件加的
        // securityHeaders 与原来的 sec_headers.securityHeaders() 是同一个 middleware
        // （下面那行已删，避免重复头）。
        self.pp_state = zigmodu.http.ProductionProfileState.init(allocator);
        errdefer self.pp_state.deinit(allocator);
        try zigmodu.http.productionProfile(&self.server, .{
            // 连接背压：超限连接立即 503（.unavailable），防 accept 洪泛。
            .max_connections = cfg.http_max_connections,
            .over_limit_response = .unavailable,
            // 单请求总预算：connFiber 据此武装 ctx.deadline_ms（0 = 无界），
            // 经 request_budget 闸门 + db.zig 的桥（opt-in）传进 zent 存储层。
            .request_timeout_ms = cfg.http_request_timeout_ms,
            .http = .{ .security_basics = false, .access_log = false, .metrics = false },
            .prometheus = false,
            .health = false,
            .dashboard = false,
            .tracing = false,
        }, &self.pp_state);
        // 传输层错误（400/408/413/431/503，路由前由框架写回）统一成 ruoyi 信封。
        zigmodu.http.setTransportErrorRenderer(envelope_mw.ruoyiTransportError);

        self.origins = try parseCorsOrigins(allocator, cfg.cors_origins);
        errdefer allocator.free(self.origins);

        self.access_log = access_log_mod.AccessLog.init(allocator, 4096);
        errdefer self.access_log.deinit();
        self.metrics = metrics_mod.Metrics.init(io);
        // Dispatcher 先于本函数栈创建,其 defer deinit 晚于 server 停止,
        // HTTP 处理期内始终存活;仅借出计数器读指针,无所有权转移。
        self.metrics.dispatcher = extra.dispatcher;
        // 数据库连接池指标:StoreEnv 是泛型类型,metrics 侧不感知其 comptime
        // 参数,这里静态持有 store_env 指针并提供快照函数——每次 /metrics
        // 抓取时现调 poolStats()。store_env 的 defer deinit 在 main 返回时才
        // 执行,晚于 server 停止,抓取期内指针有效。
        const PoolStatsSource = struct {
            var env: @TypeOf(extra.store_env) = undefined;
            fn snapshot() ?db_mod.PoolStats {
                return env.poolStats();
            }
            /// zent 池指标桥：渲染 `zent_pool_*` 文本（借出等待直方图等）。
            fn writePool(w: *std.Io.Writer) anyerror!void {
                return env.writePoolPrometheus(w);
            }
        };
        PoolStatsSource.env = extra.store_env;
        self.metrics.pool_stats_fn = PoolStatsSource.snapshot;
        self.metrics.pool_prometheus_fn = PoolStatsSource.writePool;
        // 请求级追踪（opt-in）：未配 ZWEQ_OTLP_ENDPOINT 时 enabled()=false，中间件直通。
        self.tracing = try tracing_mw.Tracing.init(allocator, io, .{
            .endpoint = cfg.otlp_endpoint,
            .service_name = cfg.otlp_service_name,
            .service_version = cfg.otlp_service_version,
            .deployment_environment = cfg.otlp_deployment_env,
            .headers_csv = cfg.otlp_headers,
            .sample_ratio = cfg.otlp_sample_ratio,
            .max_pending = 1024,
        });
        errdefer self.tracing.deinit();
        if (self.tracing.enabled()) {
            std.log.info("[trace] OTLP 导出已启用: {s} (service={s}, ratio={d:.2})", .{ cfg.otlp_endpoint, cfg.otlp_service_name, self.tracing.sample_ratio });
        }
        try self.server.addMiddleware(self.tracing.middleware());
        try self.server.addMiddleware(real_ip_mod.realIp());
        try self.server.addMiddleware(request_log_mod.requestLog());
        try self.server.addMiddleware(self.metrics.middleware());
        try self.server.addMiddleware(envelope_mw.ruoyiEnvelope());
        // 容量类 DB 错误 → 503（见 middleware/db_error.zig）；挂在预算闸门外面，
        // 让「预算耗尽 → 408」优先。
        try self.server.addMiddleware(db_error.dbErrorGate());
        // 请求级 DB lease（zent 0.99.5 pool.lease()）：懒借一条连接、整请求复用。
        // 必须紧跟在 dbErrorGate 之后：借连接失败的 503 归类要经它。
        // ZWEQ_DB_LEASE=0 可关（回到每语句借还；高并发下 p99 更稳）。
        if (cfg.db_lease_enabled) try self.server.addMiddleware(@import("middleware_db_lease.zig").leaseScope());
        try self.server.addMiddleware(request_budget.budgetGate(cfg.request_budget_enabled));
        try self.server.addMiddleware(self.access_log.middleware());
        try self.server.addMiddleware(try zigmodu.http.http_middleware.cors(.{ .allow_origins = self.origins }));
        try self.server.addMiddleware(license_mw.licenseGate(&svc_state.cloud_svc));

        self.slot = .{};
        errdefer self.slot.deinit();

        const jwt_auth_mw = try zigmodu.http.http_middleware.jwtAuthFromCatalogWithPermissions(
            &svc_state.sec.module,
            &self.slot,
            catalog_permissions.load,
            .{
                .skip_prefixes = &.{
                    "health",
                    "api/v1/health",
                    "metrics",
                    "api/pay/v3/notify",
                    "wx",
                    "uploads",
                    "openapi.json",
                    "docs",
                    "scalar",
                },
            },
        );
        // public access 的 app module 路径跳过 JWT（app_proxy 里仍查订阅/module/套餐）。
        try self.server.addMiddleware(app_proxy_mw.appPublicJwtBypass(jwt_auth_mw, &svc_state.apps_svc, svc_state.default_tenant_id));
        try self.server.addMiddleware(try zigmodu.http.http_middleware.permissionGateWith(&self.slot, .{ .mode = .rbac }));
        try self.server.addMiddleware(mw.tokenVersionGuard(&svc_state.sec, &svc_state.store));
        // Caddy 式 builtin App 订阅闸门（shop.content/shop.catalog）：未订阅 → 402。
        // 必须在 module gate 之前：订阅通过后才轮到模块停用 403。
        try self.server.addMiddleware(app_subscription_mw.builtinSubscriptionGate(&self.slot, &svc_state.apps_svc, svc_state.default_tenant_id));
        // 租户级模块闸门（P0）：路由目录里的 module 归属 → 查 AppModule.status。
        // 必须在 JWT 之后（tenant 来自 JWT 的 aud attr）。
        try self.server.addMiddleware(module_gate_mw.moduleGate(&self.slot, &svc_state.module_svc, svc_state.default_tenant_id));
        // App 反向代理：/api/v1/apps/{slug}/x/{rest} → sidecar（订阅闸门 + 身份头 + HMAC）。
        try self.server.addMiddleware(app_proxy_mw.appProxy(&svc_state.apps_svc, svc_state.default_tenant_id, cfg.apps_allow_private_base_url, &self.apps_limiter));
        errdefer app_proxy_mw.deinitCache(allocator);

        self.app_state = {};
        self.router = zigmodu.http.Router(void).init(io, allocator, &self.server, &self.app_state);
        errdefer self.router.deinit();
        var v1_scope = self.router.scope("/api/v1");
        var auth_limited = try v1_scope.use(mw_rate.perIpRateLimit(&self.auth_limiter));
        try auth_limited.mount(auth.api.AuthApi(@TypeOf(svc_state.user_svc)), &self.auth_api);
        try v1_scope.mount(user.api.UserApi(@TypeOf(svc_state.user_svc)), &self.user_api);

        try v1_scope.mount(task.api.TaskApi(@TypeOf(svc_state.task_svc), @TypeOf(svc_state.user_svc)), &self.task_api);
        try v1_scope.mount(file.api.FileApi(@TypeOf(svc_state.file_svc), @TypeOf(svc_state.user_svc)), &self.file_api);
        try v1_scope.mount(notify.api.NotificationApi(@TypeOf(svc_state.notify_svc), @TypeOf(svc_state.user_svc)), &self.notify_api);
        try v1_scope.mount(tenant.api.TenantApi(@TypeOf(svc_state.tenant_svc), @TypeOf(svc_state.user_svc)), &self.tenant_api);
        try v1_scope.mount(account.api.AccountApi(@TypeOf(svc_state.account_svc), @TypeOf(svc_state.user_svc)), &self.account_api);
        try v1_scope.mount(permission.api.PermissionApi(@TypeOf(svc_state.role_svc), @TypeOf(svc_state.user_svc)), &self.permission_api);
        try v1_scope.mount(setting.api.SettingApi(@TypeOf(svc_state.setting_svc), @TypeOf(svc_state.user_svc)), &self.setting_api);
        try v1_scope.mount(rule.api.RuleApi(@TypeOf(svc_state.rule_svc), @TypeOf(svc_state.user_svc)), &self.rule_api);
        try v1_scope.mount(member.api.MemberApi(@TypeOf(svc_state.member_svc), @TypeOf(svc_state.user_svc)), &self.member_api);
        try v1_scope.mount(message.api.MessageApi(@TypeOf(svc_state.wechat_svc), @TypeOf(svc_state.user_svc)), &self.message_api);
        try v1_scope.mount(appmod.api.ModuleApi(@TypeOf(svc_state.module_svc), @TypeOf(svc_state.user_svc)), &self.module_api);
        try v1_scope.mount(payment.api.PaymentApi(@TypeOf(svc_state.payment_svc), @TypeOf(svc_state.user_svc)), &self.payment_api);
        try v1_scope.mount(app_bff.api.AppBffApi(@TypeOf(svc_state.account_svc), @TypeOf(svc_state.module_svc), @TypeOf(svc_state.user_svc)), &self.app_bff_api);
        // fan 端 BFF 挂 per-openid 限流：只约束 fan_econ_rules 表内的 8 个经济端点，
        // 两个模块下的其他 fan 路由（资料/列表等）不受影响。
        var fan_limited = try v1_scope.use(mw_rate.perOpenidRateLimit(&self.fan_openid_limiter));
        try fan_limited.mount(app_bff.fan_api.FanAppApi(@TypeOf(svc_state.user_svc), @TypeOf(svc_state.fan_store), @TypeOf(svc_state.points_svc), @TypeOf(svc_state.coupon_svc), @TypeOf(svc_state.lucky_draw_svc), @TypeOf(svc_state.module_svc), @TypeOf(svc_state.payment_svc)), &self.fan_app_api);
        try fan_limited.mount(app_bff.fan_scene_api.FanSceneApi(@TypeOf(svc_state.user_svc), @TypeOf(svc_state.checkin_svc), @TypeOf(svc_state.vote_svc), @TypeOf(svc_state.seckill_svc), @TypeOf(svc_state.member_card_svc), @TypeOf(svc_state.distribution_svc), @TypeOf(svc_state.module_svc)), &self.fan_scene_api);
        try v1_scope.mount(cloud.api.CloudApi(@TypeOf(svc_state.cloud_svc), @TypeOf(svc_state.user_svc)), &self.cloud_api);
        try v1_scope.mount(material.api.MaterialApi(@TypeOf(svc_state.material_svc), @TypeOf(svc_state.user_svc)), &self.material_api);
        try v1_scope.mount(checkin.api.CheckinApi(@TypeOf(svc_state.checkin_svc), @TypeOf(svc_state.user_svc)), &self.checkin_api);
        try v1_scope.mount(lucky_draw.api.LuckyDrawApi(@TypeOf(svc_state.lucky_draw_svc), @TypeOf(svc_state.user_svc)), &self.lucky_draw_api);
        try v1_scope.mount(coupon.api.CouponApi(@TypeOf(svc_state.coupon_svc), @TypeOf(svc_state.user_svc)), &self.coupon_api);
        try v1_scope.mount(vote.api.VoteApi(@TypeOf(svc_state.vote_svc), @TypeOf(svc_state.user_svc)), &self.vote_api);
        try v1_scope.mount(seckill.api.SeckillApi(@TypeOf(svc_state.seckill_svc), @TypeOf(svc_state.user_svc)), &self.seckill_api);
        try v1_scope.mount(member_card.api.MemberCardApi(@TypeOf(svc_state.member_card_svc), @TypeOf(svc_state.user_svc)), &self.member_card_api);
        try v1_scope.mount(distribution.api.DistributionApi(@TypeOf(svc_state.distribution_svc), @TypeOf(svc_state.user_svc)), &self.distribution_api);
        var shop_limited = try v1_scope.use(mw_rate.perIpRateLimit(&self.shop_limiter));
        try shop_limited.mount(shop.api.ShopApi(@TypeOf(svc_state.shop_svc), @TypeOf(svc_state.user_svc)), &self.shop_api);
        try v1_scope.mount(menu.api.MenuApi(@TypeOf(svc_state.menu_svc), @TypeOf(svc_state.user_svc)), &self.menu_api);
        try v1_scope.mount(points.api.PointsApi(@TypeOf(svc_state.points_svc), @TypeOf(svc_state.user_svc)), &self.points_api);
        try v1_scope.mount(app_runtime.api.AppsApi(@TypeOf(svc_state.apps_svc)), &self.apps_api);
        try v1_scope.mount(audit.api.AuditApi(@TypeOf(svc_state.audit_svc), @TypeOf(svc_state.user_svc)), &self.audit_api);
        try v1_scope.mount(mail_template.api.MailTemplateApi(@TypeOf(svc_state.template_svc), @TypeOf(svc_state.user_svc)), &self.mail_template_api);
        try v1_scope.mount(ai.api.AiApi(@TypeOf(svc_state.ai_svc), @TypeOf(svc_state.user_svc)), &self.ai_api);
        try v1_scope.mount(system.api.SystemApi(@TypeOf(svc_state.cache), @TypeOf(svc_state.task_svc)), &self.system_api);

        // 微信服务器回调：公开路由，签名校验在 service 内。全局限流防洪水。
        var wx_scope = self.router.scope("/wx");
        var wx_limited = try wx_scope.use(zigmodu.http.rateLimitMiddleware(&self.wx_limiter));
        try wx_limited.mount(message.api.MessageApi(@TypeOf(svc_state.wechat_svc), @TypeOf(svc_state.user_svc)).Wx, &self.message_api);

        self.slot.set(try self.router.finish());

        // OpenAPI/Swagger/Scalar docs: READ-ONLY public routes generated from the
        // route catalog. Registered via `server.addRoute` (same pattern as the
        // health/metrics probes) because the catalog is already finalized above and
        // `openApiRoutes` returns a runtime `[3]RouteSpec` tuple that cannot be fed
        // to the comptime `Scoped.mount`. The three 1-arg handlers below are exactly
        // what `openApiRoutes` wraps, and the runtime OpenAPI svc_state.store is seeded here.
        // The auth middleware already skips these paths (`skip_prefixes` includes
        // "openapi.json", "docs", "scalar").
        try self.server.addRoute(.{
            .method = .GET,
            .path = "openapi.json",
            .handler = try zigmodu.http.openApiFromCatalog(&self.slot, .{
                .title = "zweq",
                .version = "0.1.0",
                .description = "zweq ComptimeRouter catalog (live)",
            }),
        });
        try self.server.addRoute(.{
            .method = .GET,
            .path = "docs",
            .handler = zigmodu.http.swaggerUiHandler("openapi.json"),
        });
        try self.server.addRoute(.{
            .method = .GET,
            .path = "scalar",
            .handler = zigmodu.http.scalarUiHandler("openapi.json"),
        });

        // Health: liveness at the server root (probe convention) and readiness
        // under the API prefix (checks the data svc_state.store).
        const Ready = struct {
            var user_store_ref: *user.persistence.UserStore = undefined;
        };
        Ready.user_store_ref = &svc_state.store;
        try self.server.addRoute(.{
            .method = .GET,
            .path = "health/live",
            .handler = struct {
                fn handle(ctx: *zigmodu.http.Context) !void {
                    try ctx.okValue(.{ .status = "UP" });
                }
            }.handle,
        });
        try self.server.addRoute(.{
            .method = .GET,
            .path = "api/v1/health/live",
            .handler = struct {
                fn handle(ctx: *zigmodu.http.Context) !void {
                    try ctx.okValue(.{ .status = "UP" });
                }
            }.handle,
        });
        try self.server.addRoute(.{
            .method = .GET,
            .path = "api/v1/health/ready",
            .handler = struct {
                fn handle(ctx: *zigmodu.http.Context) !void {
                    var probe = Ready.user_store_ref.listUsers(1, 1, null, null, null, false) catch {
                        try ctx.sendErrorResponse(503, 503, "数据库不可用");
                        return;
                    };
                    // 探针只为「能不能读库」，结果必须用 **svc_state.store 分配器**释放：行与切片
                    // 都由 UserStore 的进程 gpa 分配，用 ctx.allocator（连接 arena，
                    // free 是 no-op）释放等于每次健康检查泄漏一整页。
                    defer Ready.user_store_ref.freeList(&probe);
                    try ctx.okValue(.{ .status = "READY" });
                }
            }.handle,
        });
        // Prometheus metrics (public, like the health probes).
        const MetricsRoute = struct {
            var metrics_ref: *metrics_mod.Metrics = undefined;
            var allow_ips: []const u8 = "";
        };
        MetricsRoute.metrics_ref = &self.metrics;
        MetricsRoute.allow_ips = cfg.metrics_allow_ips;
        try self.server.addRoute(.{
            .method = .GET,
            .path = "metrics",
            .handler = struct {
                fn handle(ctx: *zigmodu.http.Context) !void {
                    // /metrics IP 白名单(空 = 允许全部;生产建议限制到监控网段)。
                    if (MetricsRoute.allow_ips.len > 0) {
                        const ip = zigmodu.http.RequestUtil.getRealIp(ctx);
                        var allowed = false;
                        var it = std.mem.splitScalar(u8, MetricsRoute.allow_ips, ',');
                        while (it.next()) |a| {
                            if (std.mem.eql(u8, std.mem.trim(u8, a, " \t"), ip)) {
                                allowed = true;
                                break;
                            }
                        }
                        if (!allowed) {
                            try ctx.sendErrorResponse(403, 403, "forbidden");
                            return;
                        }
                    }
                    const body = try MetricsRoute.metrics_ref.renderPrometheus(ctx.allocator, zigmodu.time.wallClockSeconds(ctx.io orelse return error.InternalError));
                    defer ctx.allocator.free(body);
                    try ctx.text(200, body);
                }
            }.handle,
        });

        // WeChat Pay v3 payment notify (public — WeChat pushes here).
        // 验签策略按站点配置梯度降级（fail-closed 优先）：
        //   ① mch_id+serial_no+private_key 齐备 → NotifyVerifier 验签+解密一体化
        //      （平台证书自动拉取/轮换/缓存，时间戳窗口防重放）——推荐姿态；
        //   ② 手工配置 wechat_pay_platform_cert → 手动验签 + 纯解密（fail-closed）；
        //   ③ 仅 APIv3 密钥 → 纯解密（解密已证明发送方持有密钥，但无来源认证，
        //      上线正式商户后请尽快升到 ①）。
        const PayNotify = struct {
            var svc: *payment.service.PaymentService = undefined;
            var settings: *setting.persistence.SettingStore = undefined;

            fn settingDup(a: std.mem.Allocator, key: []const u8) ?[]u8 {
                const row_opt = settings.get(1, key) catch return null;
                const row = row_opt orelse return null;
                // 行由 **svc_state.store 的进程分配器** dup 出来（persistence.dup），必须用同一个
                // 分配器释放；用 a（ctx.allocator = 连接 arena）释放是 no-op → 每次回调
                // 泄漏 key+value（e2e 停机泄漏门禁抓到）。
                defer row.free(settings.allocator);
                if (row.value.len == 0) return null;
                return a.dupe(u8, row.value) catch null;
            }
        };
        PayNotify.svc = &svc_state.payment_svc;
        PayNotify.settings = &svc_state.setting_store;
        try self.server.addRoute(.{
            .method = .POST,
            .path = "api/pay/v3/notify",
            .handler = struct {
                fn handle(ctx: *zigmodu.http.Context) !void {
                    const body = ctx.body orelse "";
                    // APIv3 密钥是解密前提：未配置直接拒绝。
                    const api_v3_key_dup = PayNotify.settingDup(ctx.allocator, "wechat_pay_apiv3_key") orelse {
                        try ctx.jsonStruct(200, .{ .code = "FAIL", .message = "未配置 APIv3 密钥" });
                        return;
                    };
                    defer ctx.allocator.free(api_v3_key_dup);

                    const headers = zwechat.pay.v3.notify.NotifyHeaders{
                        .signature = ctx.header("Wechatpay-Signature") orelse "",
                        .timestamp = ctx.header("Wechatpay-Timestamp") orelse "",
                        .nonce = ctx.header("Wechatpay-Nonce") orelse "",
                        .serial = ctx.header("Wechatpay-Serial") orelse "",
                        .signature_type = ctx.header("Wechatpay-Signature-Type") orelse "",
                    };

                    // ① 一体化验签+解密（商户证书材料齐备时）。
                    const mch_id = PayNotify.settingDup(ctx.allocator, "wechat_pay_mchid");
                    defer if (mch_id) |m| ctx.allocator.free(m);
                    const serial_no = PayNotify.settingDup(ctx.allocator, "wechat_pay_serial_no");
                    defer if (serial_no) |s| ctx.allocator.free(s);
                    const private_key = PayNotify.settingDup(ctx.allocator, "wechat_pay_private_key");
                    defer if (private_key) |p| ctx.allocator.free(p);

                    var handled = false;
                    var verify_note: []const u8 = "";
                    if (mch_id != null and serial_no != null and private_key != null) {
                        const plain = PayNotify.svc.verifyAndDecryptV3Notify(ctx.allocator, .{
                            .app_id = "",
                            .mch_id = mch_id.?,
                            .api_v3_key = api_v3_key_dup,
                            .serial_no = serial_no.?,
                            .private_key_pem = private_key.?,
                        }, headers, body) catch |err| {
                            std.log.warn("[pay/v3] notify 验签/解密失败（{s}），已拒绝", .{@errorName(err)});
                            try ctx.jsonStruct(200, .{ .code = "FAIL", .message = "验签失败" });
                            return;
                        };
                        defer ctx.allocator.free(plain);
                        handled = PayNotify.svc.processV3Plaintext(ctx.allocator, plain) catch false;
                        verify_note = "verifier";
                    } else {
                        // ② 手工平台证书（配置了则强制验签）。
                        const cert_opt = PayNotify.settings.get(1, "wechat_pay_platform_cert") catch null;
                        if (cert_opt) |cert| {
                            // 同 settingDup：行归 svc_state.store 分配器所有，不能用连接 arena 释放。
                            defer cert.free(PayNotify.settings.allocator);
                            if (cert.value.len > 0) {
                                const ok = PayNotify.svc.verifyV3NotifySignature(ctx.allocator, cert.value, headers.timestamp, headers.nonce, headers.signature, body) catch false;
                                if (!ok) {
                                    try ctx.jsonStruct(200, .{ .code = "FAIL", .message = "验签失败" });
                                    return;
                                }
                                verify_note = "manual-cert";
                            }
                        }
                        // ③ 纯解密（含证书已验签后的解密）。
                        handled = PayNotify.svc.handleV3Notify(ctx.allocator, api_v3_key_dup, body) catch false;
                    }
                    std.log.info("[pay/v3] notify 处理完成 handled={} verify={s}", .{ handled, verify_note });
                    if (handled) {
                        try ctx.jsonStruct(200, .{ .code = "SUCCESS", .message = "成功" });
                    } else {
                        try ctx.jsonStruct(200, .{ .code = "FAIL", .message = "处理失败" });
                    }
                }
            }.handle,
        });

        // Static hosting: SPA 与 /uploads 的 server 级中间件装配在 wiring/static.zig。
        try wiring_static.install(&self.server, cfg.static_dir, cfg.upload_dir);
    }

    /// 逆序释放 init 期间登记的资源（与拆分前 main 的 LIFO defer 顺序逐项一致）。
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.slot.deinit();
        self.router.deinit();
        app_proxy_mw.deinitCache(allocator);
        self.tracing.deinit();
        self.access_log.deinit();
        allocator.free(self.origins);
        self.server.deinit();
        self.pp_state.deinit(allocator);
        self.fan_registry.deinit();
        self.apps_registry.deinit();
        self.shop_registry.deinit();
        self.wx_limiter.deinit();
        self.auth_registry.deinit();
    }
};

/// Parse `ZWEQ_CORS_ORIGINS` ("*" or a comma-separated allow-list) into
/// the `[]const []const u8` slice the CORS middleware expects.
fn parseCorsOrigins(allocator: std.mem.Allocator, spec: []const u8) ![]const []const u8 {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (std.mem.eql(u8, trimmed, "*") or trimmed.len == 0) {
        return allocator.dupe([]const u8, &.{"*"});
    }
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |raw| {
        const origin = std.mem.trim(u8, raw, " \t");
        if (origin.len > 0) try out.append(allocator, origin);
    }
    if (out.items.len == 0) return allocator.dupe([]const u8, &.{"*"});
    return out.toOwnedSlice(allocator);
}
