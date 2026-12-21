//! wiring/services.zig — 领域 store/service 的构造、互相注入与 WireServices 装配。
//!
//! 原样自 `main.zig` 的 Domain services 块搬出：初始化顺序、指针/自引用关系、
//! 常驻资源的清理顺序（deinit 逆序）与拆分前一致。`State` 留在 `main()` 的栈帧里，
//! 所有内部指针都指向 `self.*` 的字段地址——因此绝不能按值复制这个结构。
//!
//! `init` 的所有 `errdefer` 与原来的 `defer` 一一对应（仅错误路径触发）；正常
//! 退出路径由 `deinit()` 按同样的逆序清理。

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const mw = @import("../middleware/auth.zig");
const catalog_permissions = @import("../middleware/catalog_permissions.zig");
const permission_seed = @import("../modules/permission/seed.zig");
const mail = @import("../services/mail.zig");
const cache_svc = @import("../services/cache.zig");
const services = @import("../services/wire.zig");
const user = @import("../modules/user/root.zig");
const task = @import("../modules/task/root.zig");
const file = @import("../modules/file/root.zig");
const notify = @import("../modules/notify/root.zig");
const tenant = @import("../modules/tenant/root.zig");
const account = @import("../modules/account/root.zig");
const permission = @import("../modules/permission/root.zig");
const setting = @import("../modules/setting/root.zig");
const rule = @import("../modules/rule/root.zig");
const member = @import("../modules/member/root.zig");
const message = @import("../modules/message/root.zig");
const appmod = @import("../modules/module/root.zig");
const payment = @import("../modules/payment/root.zig");
const cloud = @import("../modules/cloud/root.zig");
const material = @import("../apps/material/root.zig");
const checkin = @import("../apps/checkin/root.zig");
const lucky_draw = @import("../apps/lucky_draw/root.zig");
const coupon = @import("../apps/coupon/root.zig");
const vote = @import("../apps/vote/root.zig");
const seckill = @import("../apps/seckill/root.zig");
const member_card = @import("../apps/member_card/root.zig");
const distribution = @import("../apps/distribution/root.zig");
const shop = @import("../apps/shop/root.zig");
const menu = @import("../modules/menu/root.zig");
const points = @import("../apps/points/root.zig");
const audit = @import("../modules/audit/root.zig");
const mail_template = @import("../modules/mail_template/root.zig");
const ai = @import("../modules/ai/root.zig");
const app_platform = @import("../modules/app_platform/root.zig");
const app_runtime = @import("../modules/app_runtime/root.zig");

pub const State = struct {
    store: user.persistence.UserStore,
    sec: zigmodu.security.AppSecurity,
    jwt_ring: zigmodu.security.JwksKeyRing,
    mailer: mail.Mailer,
    cache: cache_svc.CacheService,
    user_svc: user.service.UserService,
    task_store: task.persistence.TaskStore,
    cron_lock_store: task.persistence.CronLockStore,
    task_svc: task.service.TaskService,
    notify_store: notify.persistence.NotificationStore,
    notify_svc: notify.service.NotificationService,
    file_store: file.persistence.FileStore,
    file_group_store: file.persistence.GroupStore,
    file_svc: file.service.FileService,
    tenant_store: tenant.persistence.TenantStore,
    tenant_svc: tenant.service.TenantService,
    account_store: account.persistence.AccountStore,
    account_svc: account.service.AccountService,
    role_store: permission.persistence.RoleStore,
    role_svc: permission.service.RoleService,
    setting_store: setting.persistence.SettingStore,
    setting_svc: setting.service.SettingService,
    rule_store: rule.persistence.RuleStore,
    rule_svc: rule.service.RuleService,
    fan_store: member.persistence.FanStore,
    member_svc: member.service.MemberService,
    tag_store: member.persistence.TagStore,
    message_store: message.persistence.MessageStore,
    wechat_svc: message.service.WechatService,
    app_module_store: appmod.persistence.ModuleStore,
    module_svc: appmod.service.ModuleService,
    apps_store: app_platform.persistence.AppsStore,
    apps_svc: app_platform.service.AppsService,
    apps_supervisor: app_runtime.supervisor.Supervisor,
    payment_store: payment.persistence.PaymentStore,
    payment_svc: payment.service.PaymentService,
    cloud_store: cloud.persistence.CloudStore,
    cloud_svc: cloud.service.CloudService,
    dyn_table_store: cloud.persistence.DynamicTableStore,
    token_cache: *zwechat.cache.Memory,
    shop_store: shop.persistence.ShopStore,
    shop_svc: shop.service.ShopService,
    material_store: material.persistence.MaterialStore,
    material_svc: material.service.MaterialService,
    checkin_store: checkin.persistence.CheckinStore,
    checkin_svc: checkin.service.CheckinService,
    lucky_draw_store: lucky_draw.persistence.DrawStore,
    lucky_draw_svc: lucky_draw.service.DrawService,
    coupon_store: coupon.persistence.CouponStore,
    coupon_svc: coupon.service.CouponService,
    vote_store: vote.persistence.VoteStore,
    vote_svc: vote.service.VoteService,
    seckill_store: seckill.persistence.SeckillStore,
    seckill_svc: seckill.service.SeckillService,
    member_card_store: member_card.persistence.MemberCardStore,
    member_card_svc: member_card.service.MemberCardService,
    distribution_store: distribution.persistence.DistributionStore,
    distribution_svc: distribution.service.DistributionService,
    menu_store: menu.persistence.MenuStore,
    menu_svc: menu.service.MenuService,
    points_store: points.persistence.PointsStore,
    points_svc: points.service.PointsService,
    audit_store: audit.persistence.AuditStore,
    audit_svc: audit.service.AuditService,
    template_store: mail_template.persistence.TemplateStore,
    template_svc: mail_template.service.MailTemplateService,
    ai_store: ai.persistence.AiStore,
    ai_svc: ai.service.AiService,
    default_tenant_id: i64,
    apps_data_dir_buf: [1024]u8,
    apps_host_base: ?[]u8,
    checkin_ctx: checkin.service.ReceiverCtx,
    lucky_draw_ctx: lucky_draw.service.ReceiverCtx,
    coupon_ctx: coupon.service.ReceiverCtx,
    vote_ctx: vote.service.ReceiverCtx,
    seckill_ctx: seckill.service.ReceiverCtx,
    member_card_ctx: member_card.service.ReceiverCtx,
    distribution_ctx: distribution.service.ReceiverCtx,

    /// 构造整个领域服务图并执行 WireServices。deps: .{allocator,io,cfg,environ_map,store_env}。
    pub fn init(self: *State, deps: anytype) !void {
        const allocator = deps.allocator;
        const io = deps.io;
        const cfg = deps.cfg;

        self.store = user.persistence.UserStore.init(allocator, deps.store_env.client);
        self.sec = zigmodu.security.AppSecurity.init(allocator, io, .{
            .jwt_secret = cfg.jwt_secret,
            .token_expiry_seconds = cfg.token_expiry_seconds,
        });
        // JWT kid 轮换（ZWEQ_JWT_SECRET_PREVIOUS）：主密钥进环做签发键，旧密钥
        // 只验不签；无 kid 的旧 token 由模块回退 jwt_secret 验证，保持可用。
        self.jwt_ring = try mw.buildJwtKeyring(allocator, cfg.jwt_secret, cfg.jwt_secret_previous);
        errdefer self.jwt_ring.deinit();
        self.sec.module.setKeyring(&self.jwt_ring);
        std.log.info("[jwt] keyring ready: {d} key(s), signing kid={s}", .{
            self.jwt_ring.count(),
            self.sec.module.signingKid() orelse "-",
        });
        self.mailer = mail.Mailer.init(
            allocator,
            io,
            cfg.smtp_host,
            cfg.smtp_port,
            cfg.smtp_username,
            cfg.smtp_password,
            cfg.smtp_from,
            cfg.smtp_starttls,
            cfg.mail_console,
        );
        errdefer self.mailer.deinit();
        self.cache = cache_svc.CacheService.init(allocator, io, cfg.cache_max_entries, cfg.cache_ttl_seconds);
        errdefer self.cache.deinit();

        self.user_svc = user.service.UserService.init(
            &self.store,
            &self.sec,
            io,
            cfg.password_token_expiration_seconds,
            cfg.verification_token_expiration_seconds,
        );
        self.task_store = task.persistence.TaskStore.init(allocator, deps.store_env.client);
        self.cron_lock_store = task.persistence.CronLockStore.init(allocator, deps.store_env.client);
        self.task_svc = task.service.TaskService.init(&self.task_store, io, cfg.task_max_attempts);
        self.notify_store = notify.persistence.NotificationStore.init(allocator, deps.store_env.client);
        self.notify_svc = notify.service.NotificationService.init(allocator, io, &self.notify_store);
        self.file_store = file.persistence.FileStore.init(allocator, deps.store_env.client);
        self.file_group_store = file.persistence.GroupStore.init(allocator, deps.store_env.client);
        self.file_svc = file.service.FileService.init(allocator, io, &self.file_store, &self.file_group_store, cfg.upload_dir, cfg.upload_max_bytes);
        try self.file_svc.ensureDir();
        self.tenant_store = tenant.persistence.TenantStore.init(allocator, deps.store_env.client);
        self.tenant_svc = tenant.service.TenantService.init(allocator, io, &self.tenant_store);
        self.default_tenant_id = try self.tenant_svc.ensureDefault();
        std.log.info("[tenant] default tenant ready (id={d})", .{self.default_tenant_id});

        self.account_store = account.persistence.AccountStore.init(allocator, deps.store_env.client);
        self.account_svc = account.service.AccountService.init(allocator, io, &self.account_store);
        self.role_store = permission.persistence.RoleStore.init(allocator, deps.store_env.client);
        catalog_permissions.init(&self.role_store);
        @import("../middleware/permission_cache.zig").enable(io);
        self.role_svc = permission.service.RoleService.init(allocator, io, &self.role_store);
        try permission_seed.seedDefaults(allocator, io, &self.role_store, self.default_tenant_id);
        self.setting_store = setting.persistence.SettingStore.init(allocator, deps.store_env.client);
        self.setting_svc = setting.service.SettingService.init(allocator, io, &self.setting_store);
        self.rule_store = rule.persistence.RuleStore.init(allocator, deps.store_env.client);
        self.rule_svc = rule.service.RuleService.init(allocator, io, &self.rule_store);
        self.fan_store = member.persistence.FanStore.init(allocator, deps.store_env.client);
        self.member_svc = member.service.MemberService.init(allocator, io, &self.fan_store);
        self.tag_store = member.persistence.TagStore.init(allocator, deps.store_env.client);
        self.message_store = message.persistence.MessageStore.init(allocator, deps.store_env.client);
        self.wechat_svc = message.service.WechatService.init(allocator, io, &self.account_svc, &self.rule_svc, &self.member_svc, &self.setting_store, &self.message_store);
        self.app_module_store = appmod.persistence.ModuleStore.init(allocator, deps.store_env.client);
        self.module_svc = appmod.service.ModuleService.init(allocator, io, &self.app_module_store);
        try self.module_svc.seedBuiltins(self.default_tenant_id);
        self.apps_store = app_platform.persistence.AppsStore.init(allocator, deps.store_env.client);
        self.apps_svc = app_platform.service.AppsService.init(allocator, io, &self.apps_store);
        // builtin App 的 app-module 启停统一走 module 服务的 module 表（host_module key）。
        app_platform.service.setModuleStateOps(.{
            .ctx = &self.module_svc,
            .isEnabledFn = struct {
                fn f(c: *anyopaque, tid: i64, module: []const u8) anyerror!bool {
                    const ms: *appmod.service.ModuleService = @ptrCast(@alignCast(c));
                    return ms.isEnabled(tid, module);
                }
            }.f,
            .setEnabledFn = struct {
                fn f(c: *anyopaque, tid: i64, module: []const u8, enabled: bool) anyerror!void {
                    const ms: *appmod.service.ModuleService = @ptrCast(@alignCast(c));
                    return ms.setEnabledByName(tid, module, enabled);
                }
            }.f,
        });
        self.apps_svc.task_svc = &self.task_svc; // manifest.events → apps.event.deliver 任务
        self.apps_svc.install_dir = cfg.apps_install_dir;
        self.apps_data_dir_buf = undefined;
        const apps_data_dir = if (cfg.apps_data_dir.len > 0)
            cfg.apps_data_dir
        else
            try std.fmt.bufPrint(&self.apps_data_dir_buf, "{s}/.data", .{cfg.apps_install_dir});
        self.apps_svc.data_dir = apps_data_dir;
        self.apps_supervisor = app_runtime.supervisor.Supervisor.init(allocator, io);
        self.apps_supervisor.health_interval_ms = cfg.apps_health_interval_ms;
        self.apps_supervisor.data_dir = apps_data_dir;
        self.apps_supervisor.environ = deps.environ_map;
        // sidecar 回调宿主 bridge 的入口（ZWEQ_APP_HOST_BASE）：本机 loopback，
        // 不信任入站 Host 头（X-Zweq-Host 只作无 env 时的兜底）。
        self.apps_host_base = std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{cfg.http_port}) catch null;
        errdefer if (self.apps_host_base) |s| allocator.free(s);
        self.apps_supervisor.host_base_url = self.apps_host_base orelse "";
        errdefer self.apps_supervisor.deinit();
        std.log.info("[module] built-in modules seeded", .{});
        self.payment_store = payment.persistence.PaymentStore.init(allocator, deps.store_env.client);
        self.payment_svc = payment.service.PaymentService.init(allocator, io, &self.payment_store);
        // App 订阅订单的 v3 回调钩子：payment 的 processV3Plaintext 找不到充值订单时
        // 交给 self.apps_svc.completeOrderFromNotify（按 out_trade_no 定位 AppOrder）。
        self.payment_svc.extra_order_hook = .{ .ctx = &self.apps_svc, .on_plaintext = struct {
            fn on(ctx: *anyopaque, alloc: std.mem.Allocator, plain: []const u8) bool {
                const asvc: *app_platform.service.AppsService = @ptrCast(@alignCast(ctx));
                return asvc.completeOrderFromNotify(alloc, plain);
            }
        }.on };
        self.cloud_store = cloud.persistence.CloudStore.init(allocator, deps.store_env.client);
        self.cloud_svc = cloud.service.CloudService.init(allocator, io, &self.cloud_store, &self.module_svc, cfg.cloud_remote_url);
        // 动态表元数据存储（manifest tables 注册 + 通用查询网关）。
        self.dyn_table_store = cloud.persistence.DynamicTableStore.init(allocator, deps.store_env.client);
        // Shared access_token self.cache（主动微信能力的地基：菜单 + 素材同步共用）.
        self.token_cache = try zwechat.cache.Memory.create(allocator);
        errdefer allocator.destroy(self.token_cache);
        errdefer self.token_cache.deinit();
        self.material_store = material.persistence.MaterialStore.init(allocator, deps.store_env.client);
        self.material_svc = material.service.MaterialService.init(allocator, io, &self.material_store, &self.account_svc, self.token_cache);
        self.checkin_store = checkin.persistence.CheckinStore.init(allocator, deps.store_env.client);
        self.checkin_svc = checkin.service.CheckinService.init(allocator, io, &self.checkin_store);
        self.lucky_draw_store = lucky_draw.persistence.DrawStore.init(allocator, deps.store_env.client);
        self.lucky_draw_svc = lucky_draw.service.DrawService.init(allocator, io, &self.lucky_draw_store);
        self.coupon_store = coupon.persistence.CouponStore.init(allocator, deps.store_env.client);
        self.coupon_svc = coupon.service.CouponService.init(allocator, io, &self.coupon_store);
        self.vote_store = vote.persistence.VoteStore.init(allocator, deps.store_env.client);
        self.vote_svc = vote.service.VoteService.init(allocator, io, &self.vote_store);
        self.seckill_store = seckill.persistence.SeckillStore.init(allocator, deps.store_env.client);
        self.seckill_svc = seckill.service.SeckillService.init(allocator, io, &self.seckill_store);
        self.member_card_store = member_card.persistence.MemberCardStore.init(allocator, deps.store_env.client);
        self.member_card_svc = member_card.service.MemberCardService.init(allocator, io, &self.member_card_store);
        self.distribution_store = distribution.persistence.DistributionStore.init(allocator, deps.store_env.client);
        self.distribution_svc = distribution.service.DistributionService.init(allocator, io, &self.distribution_store);
        self.menu_store = menu.persistence.MenuStore.init(allocator, deps.store_env.client);
        self.menu_svc = menu.service.MenuService.init(allocator, io, &self.menu_store, &self.account_svc, self.token_cache);
        self.points_store = points.persistence.PointsStore.init(allocator, deps.store_env.client);
        self.points_svc = points.service.PointsService.init(allocator, io, &self.points_store, &self.fan_store);

        self.audit_store = audit.persistence.AuditStore.init(allocator, deps.store_env.client);
        self.audit_svc = audit.service.AuditService.init(allocator, io, &self.audit_store);

        self.template_store = mail_template.persistence.TemplateStore.init(allocator, deps.store_env.client);
        self.template_svc = mail_template.service.MailTemplateService.init(allocator, io, &self.template_store);

        self.ai_store = ai.persistence.AiStore.init(allocator, deps.store_env.client);
        self.ai_svc = try ai.service.AiService.init(allocator, io, &self.ai_store, .{
            .key_secret = cfg.ai_key_secret,
            .daily_run_limit = cfg.ai_daily_run_limit,
        }, .{
            .user_store = &self.store,
            .task_store = &self.task_store,
            .audit_store = &self.audit_store,
            .tenant_store = &self.tenant_store,
            .ai_store = &self.ai_store,
            .notify_svc = &self.notify_svc,
        });
        errdefer self.ai_svc.deinit();

        // ── Post-init wiring: pointer fields, setters, license injection and the
        // WeChat module receiver registrations are done in services.WireServices.
        // The ReceiverCtx storage lives here because the callback engine retains
        // those addresses for the process lifetime; the helper fills them in.
        self.checkin_ctx = undefined;
        self.lucky_draw_ctx = undefined;
        self.coupon_ctx = undefined;
        self.vote_ctx = undefined;
        self.seckill_ctx = undefined;
        self.member_card_ctx = undefined;
        self.distribution_ctx = undefined;
        try services.WireServices(io, .{
            .allocator = allocator,
            .default_tenant_id = self.default_tenant_id,
            .account_svc = &self.account_svc,
            .member_svc = &self.member_svc,
            .tag_store = &self.tag_store,
            .setting_svc = &self.setting_svc,
            .module_svc = &self.module_svc,
            .cache = &self.cache,
            .token_cache = self.token_cache,
            .cloud_svc = &self.cloud_svc,
            .driver = deps.store_env.asDriver(),
            .dyn_table_store = &self.dyn_table_store,
            .wechat_svc = &self.wechat_svc,
            .ai_svc = &self.ai_svc,
            .checkin_svc = &self.checkin_svc,
            .checkin_ctx = &self.checkin_ctx,
            .lucky_draw_svc = &self.lucky_draw_svc,
            .lucky_draw_ctx = &self.lucky_draw_ctx,
            .coupon_svc = &self.coupon_svc,
            .coupon_ctx = &self.coupon_ctx,
            .vote_svc = &self.vote_svc,
            .vote_ctx = &self.vote_ctx,
            .seckill_svc = &self.seckill_svc,
            .seckill_ctx = &self.seckill_ctx,
            .member_card_svc = &self.member_card_svc,
            .member_card_ctx = &self.member_card_ctx,
            .distribution_svc = &self.distribution_svc,
            .distribution_ctx = &self.distribution_ctx,
        });
        std.log.info("[cloud] license check: licensed={} (remote={s})", .{ self.cloud_svc.isLicensed(), cfg.cloud_remote_url });
        self.shop_store = shop.persistence.ShopStore.init(allocator, deps.store_env.client);
        self.shop_svc = shop.service.ShopService.init(allocator, io, &self.shop_store);
        self.shop_svc.dist_svc = &self.distribution_svc; // 订单支付 → 分销三级分佣
        self.shop_svc.member_svc = &self.member_card_svc; // 支付 → 会员积分累计
        // 下单优惠券核销走 self.coupon_svc.redeemOnOrder（service 事务内窄出口，见
        // docs/ARCHITECTURE.md「模块依赖与边界」）；邀请达标发券：
        self.shop_svc.coupon_svc = &self.coupon_svc;
        self.shop_svc.payment_svc = &self.payment_svc; // 余额支付扣钱包
        self.shop_svc.fan_store = &self.fan_store; // openid → fan_id
        self.shop_svc.task_svc = &self.task_svc; // webhook 投递经持久任务队列(webhook.deliver)
        // 事件驱动：订单支付 → 分销分佣 + 会员积分（解耦消费，替代同步钩子）。
        {
            const OrderPaidBus = shop.service.OrderPaidBus;
            var order_paid_bus = OrderPaidBus.init(allocator);
            const OrderPaidCtx = struct {
                var shop_ref: *shop.service.ShopService = undefined;
                fn onPaid(e: shop.service.OrderPaidEvent) void {
                    const s = shop_ref;
                    const o_opt = s.getOrder(e.order_id) catch return;
                    const o = o_opt orelse return;
                    defer o.free(s.allocator);
                    const pay_amount_cents = std.fmt.parseInt(i64, o.pay_amount, 10) catch 0;
                    // 分销三级分佣。
                    if (s.dist_svc) |ds| {
                        const dist_mod = @import("../apps/distribution/service.zig");
                        const dsvc: *dist_mod.DistributionService = @ptrCast(@alignCast(ds));
                        _ = dsvc.distribute(e.tenant_id, e.account_id, o.openid, pay_amount_cents) catch |err| {
                            std.log.err("[distribution] order.paid 分佣失败 order_id={d} err={s}", .{ e.order_id, @errorName(err) });
                        };
                    }
                    // 会员积分累计（1 元 = 1 积分）。
                    if (s.member_svc) |ms| {
                        const mc_mod = @import("../apps/member_card/service.zig");
                        const msvc: *mc_mod.MemberCardService = @ptrCast(@alignCast(ms));
                        _ = msvc.adjust(e.tenant_id, e.account_id, o.openid, @divTrunc(pay_amount_cents, 100)) catch |err| {
                            std.log.err("[member_card] order.paid 积分累计失败 order_id={d} err={s}", .{ e.order_id, @errorName(err) });
                        };
                    }
                    // Webhook 推送（事件开放出口；经 self.task_svc 入队 webhook.deliver）。
                    s.dispatchWebhooks("order.paid", e.tenant_id, e.account_id, e.order_id);
                }
            };
            OrderPaidCtx.shop_ref = &self.shop_svc;
            order_paid_bus.subscribe(OrderPaidCtx.onPaid) catch |err| {
                std.log.err("[shop] order_paid_bus 订阅失败,支付后分佣/积分/webhook 均不会触发: {s}", .{@errorName(err)});
            };
            self.shop_svc.order_paid_bus = &order_paid_bus;
            // 生命周期：bus 随主循环存活（栈变量，作用域到 main 结束）——需提升到函数级。
            // 此处用堆分配避免悬挂。ReleaseFast 下 `unreachable` 是 UB，OOM 用 panic 报告。
            const heap_bus = allocator.create(OrderPaidBus) catch @panic("order_paid_bus: out of memory");
            heap_bus.* = order_paid_bus;
            self.shop_svc.order_paid_bus = heap_bus;
        }
    }

    /// 逆序释放 init 期间登记的资源（与拆分前 main 的 LIFO defer 顺序一致）。
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.ai_svc.deinit();
        self.token_cache.deinit();
        allocator.destroy(self.token_cache);
        self.apps_supervisor.deinit();
        if (self.apps_host_base) |s| allocator.free(s);
        self.cache.deinit();
        self.mailer.deinit();
        self.jwt_ring.deinit();
    }
};
