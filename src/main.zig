//! zweq — a production-grade admin framework built on zigmodu + zent.
//!
//! Single binary serves the JSON admin API; the Solid SPA in `web/`
//! talks to it over `/api/v1`. Run:
//!   zig build run                          # sqlite (zweq.db)
//!   ZWEQ_DB_DRIVER=postgres ZWEQ_PG_CONNINFO='host=... dbname=zweq user=postgres password=...' zig build run
//!   zig build admin -- --email you@example.com   # create the first admin
//!
//! Feature surface:
//!   auth (register/login/logout/reset/verify/me/profile/password), user CRUD,
//!   durable background tasks + dispatcher, email (SMTP + console), cache,
//!   file uploads, notifications, cron housekeeping, access logs, security
//!   headers, health/ready probes, runtime diagnostics.

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const config_mod = @import("config.zig");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");
const access_log_mod = @import("middleware/access_log.zig");
const sec_headers = @import("middleware/security_headers.zig");
const metrics_mod = @import("middleware/metrics.zig");
const real_ip_mod = @import("middleware/real_ip.zig");
const request_log_mod = @import("middleware/request_log.zig");
const license_mw = @import("middleware/license.zig");
const mw_rate = @import("middleware/rate_limit.zig");
const mw = @import("middleware/auth.zig");
const catalog_permissions = @import("middleware/catalog_permissions.zig");
const envelope_mw = @import("middleware/envelope.zig");
const request_budget = @import("middleware/request_budget.zig");
const db_error = @import("middleware/db_error.zig");
const tracing_mw = @import("middleware/tracing.zig");
const module_gate_mw = @import("middleware/module_gate.zig");
const app_proxy_mw = @import("middleware/app_proxy.zig");
const app_subscription_mw = @import("middleware/app_subscription.zig");
const permission_seed = @import("modules/permission/seed.zig");
const mail = @import("services/mail.zig");
const cache_svc = @import("services/cache.zig");
const services = @import("services/wire.zig");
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
const panic_hook = @import("middleware/panic_hook.zig");

/// 请求上下文感知的 panic 钩子：panic 前先把当事请求(METHOD /path)打到
/// stderr，再交回默认 panic。语义同 zigmodu api/PanicHook.zig，因上游该
/// 文件引用了已移除的 std.posix.write（lazy analysis 漏网）而本地复刻，
/// 见 src/middleware/panic_hook.zig。
pub const panic = panic_hook.hook;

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

/// Set by SIGINT/SIGTERM so the main thread can stop the server gracefully.
const ShutdownFlag = struct {
    var requested = std.atomic.Value(bool).init(false);
};

fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    ShutdownFlag.requested.store(true, .release);
}

/// Shared state for scheduled housekeeping jobs (single background thread —
/// zent's SQLite driver is a single connection).
const CleanupCtx = struct {
    io: std.Io,
    user_store: *user.persistence.UserStore,
    notify_store: *notify.persistence.NotificationStore,
    audit_store: *audit.persistence.AuditStore,
    password_token_max_age: i64,
    verification_token_max_age: i64,
    notification_max_age: i64,
    audit_retention_seconds: i64,
};

/// App sidecar 托管的领导选举：cron_locks 租约 `apps.supervisor` 只让一个实例跑
/// supervisor 自动拉起（多实例部署时避免同一 sidecar 被起两次）。
const AppsSupervisorCtx = struct {
    svc: *app_platform.service.AppsService,
    sup: *app_runtime.supervisor.Supervisor,
    tenant_id: i64,
};

/// App 宿主事件 durable outbox 的 poller（dispatcher 的 scheduled job）。
/// 多实例安全：outbox 行的 claim 是 CAS 租约（claim_owner + claimed_until），
/// 定时 job 本身还有 cron_locks 领导锁（短 TTL 30s，crash 后快速易主）。
const EventOutboxCtx = struct { svc: *app_platform.service.AppsService };

fn jobAppsEventOutbox(ctx: ?*anyopaque) void {
    const c: *EventOutboxCtx = @ptrCast(@alignCast(ctx orelse return));
    c.svc.pollEventOutbox();
}

fn jobAppsEventOutboxPrune(ctx: ?*anyopaque) void {
    const c: *EventOutboxCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.svc.io);
    _ = c.svc.purgeEventOutbox(now - 7 * 24 * 3600);
}

fn jobAppsSupervisor(ctx: ?*anyopaque) void {
    const c: *AppsSupervisorCtx = @ptrCast(@alignCast(ctx orelse return));
    const rows = c.svc.list(c.tenant_id) catch |err| {
        std.log.warn("[apps] supervisor tick: 列 App 失败 {s}", .{@errorName(err)});
        return;
    };
    defer {
        for (rows) |r| r.free(c.svc.allocator);
        c.svc.allocator.free(rows);
    }
    for (rows) |r| {
        if (!std.mem.eql(u8, r.status, "active")) continue;
        c.sup.autoStart(r.slug, r.manifest, r.base_url, r.tenant_id, r.secret) catch |err| switch (err) {
            error.NoServerCmd => {},
            error.InvalidManifest => {},
            error.ShuttingDown => {},
            else => std.log.warn("[apps] sidecar 自动拉起失败 slug={s} err={s}", .{ r.slug, @errorName(err) }),
        };
    }
}

fn jobTokensCleanup(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.user_store.purgeExpiredPasswordTokens(now, c.password_token_max_age) catch |err| {
        std.log.err("[cleanup] tokens.cleanup 清理过期密码重置令牌失败: {s}", .{@errorName(err)});
    };
    _ = c.user_store.purgeExpiredEmailVerifications(now, c.verification_token_max_age) catch |err| {
        std.log.err("[cleanup] tokens.cleanup 清理过期邮箱验证令牌失败: {s}", .{@errorName(err)});
    };
}

fn jobNotifyPrune(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.notify_store.purgeOlderThan(now, c.notification_max_age) catch |err| {
        std.log.err("[cleanup] notify.prune 清理过期通知失败: {s}", .{@errorName(err)});
    };
}

fn jobAuditPrune(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.audit_store.purgeOlderThan(now, c.audit_retention_seconds) catch |err| {
        std.log.err("[cleanup] audit.prune 清理过期审计日志失败: {s}", .{@errorName(err)});
    };
}

pub fn main(init: std.process.Init) !void {
    // macOS 主线程栈 8MB：全量 schema 的 Client（85KB）被 ~30 个 store 按值内嵌，
    // main 的栈帧已 ~7.4MB——加了 App 市场两张表后溢出，启动即 segfault。
    // 把真正的主逻辑放到大栈线程（默认 16MB）里跑，主线程只负责 join。
    var err_out: ?anyerror = null;
    const th = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, mainBodyThread, .{ init, &err_out });
    th.join();
    if (err_out) |e| return e;
}

fn mainBodyThread(init: std.process.Init, err_out: *?anyerror) void {
    mainBody(init) catch |e| {
        err_out.* = e;
    };
}

fn mainBody(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const cfg = config_mod.Config.fromEnv(init.environ_map);
    // 生产（PostgreSQL 或 ZWEQ_ENV=production）fail-closed：JWT 密钥与
    // CORS 白名单都必须显式配置，且密钥不能仍是默认占位值或过短(<16)——
    // 可猜测的签名密钥等于认证旁路。任一不满足即拒绝启动；逐项诊断走
    // zigmodu Preflight（报告见日志）。
    const prod_like = std.mem.eql(u8, cfg.db_driver, "postgres") or
        std.mem.eql(u8, cfg.zweq_env, "production");
    if (prod_like) {
        var env_ctx = zigmodu.Preflight.EnvCheck.fromMap(init.environ_map, &.{ "ZWEQ_JWT_SECRET", "ZWEQ_CORS_ORIGINS" });
        var secret_ctx = zigmodu.Preflight.SecretCheck{ .secret = cfg.jwt_secret, .min_len = 16 };
        var report = zigmodu.Preflight.run(allocator, &.{
            zigmodu.Preflight.envCheck(&env_ctx),
            zigmodu.Preflight.secretCheck(&secret_ctx),
        });
        defer report.deinit();
        report.log();
        if (!report.ok()) {
            std.log.err("生产环境配置校验失败：ZWEQ_JWT_SECRET / ZWEQ_CORS_ORIGINS 未显式设置，或 JWT 密钥为默认占位值/长度不足 16，拒绝启动。", .{});
            return error.PreflightFailed;
        }
    }
    std.log.info("zweq starting (db={s}, port={d})", .{ cfg.db_driver, cfg.http_port });

    // ── Data store: zent driver + schema-as-code migration ──
    const kind: db_mod.DriverKind = if (std.mem.eql(u8, cfg.db_driver, "postgres")) .postgres else .sqlite;
    const dsn = if (kind == .postgres) cfg.pg_conninfo else cfg.sqlite_path;
    var store_env = try db_mod.StoreEnv(schema.infos, .{
        tenant.persistence.infos,
        user.persistence.infos,
        task.persistence.infos,
        file.persistence.infos,
        notify.persistence.infos,
        audit.persistence.infos,
        mail_template.persistence.infos,
        ai.persistence.provider_infos,
        ai.persistence.session_infos,
        ai.persistence.message_infos,
        ai.persistence.approval_infos,
        ai.persistence.run_infos,
        account.persistence.infos,
        permission.persistence.infos,
        setting.persistence.infos,
        rule.persistence.infos,
        member.persistence.infos,
        message.persistence.infos,
        appmod.persistence.infos,
        payment.persistence.infos,
        cloud.persistence.infos,
        material.persistence.infos,
        checkin.persistence.infos,
        lucky_draw.persistence.infos,
        coupon.persistence.infos,
        vote.persistence.infos,
        seckill.persistence.infos,
        member_card.persistence.infos,
        distribution.persistence.infos,
        shop.persistence.infos,
        menu.persistence.infos,
        points.persistence.infos,
        app_platform.persistence.infos,
    }).openWith(allocator, kind, dsn, db_mod.PoolEnv.fromEnv(init.environ_map));
    defer store_env.deinit();
    std.log.info("[zent] migrated schema via {s} ({s})", .{ @tagName(kind), dsn });

    // ── Domain services ──
    var store = user.persistence.UserStore.init(allocator, store_env.client);
    var sec = zigmodu.security.AppSecurity.init(allocator, io, .{
        .jwt_secret = cfg.jwt_secret,
        .token_expiry_seconds = cfg.token_expiry_seconds,
    });
    // JWT kid 轮换（ZWEQ_JWT_SECRET_PREVIOUS）：主密钥进环做签发键，旧密钥
    // 只验不签；无 kid 的旧 token 由模块回退 jwt_secret 验证，保持可用。
    var jwt_ring = try mw.buildJwtKeyring(allocator, cfg.jwt_secret, cfg.jwt_secret_previous);
    defer jwt_ring.deinit();
    sec.module.setKeyring(&jwt_ring);
    std.log.info("[jwt] keyring ready: {d} key(s), signing kid={s}", .{
        jwt_ring.count(),
        sec.module.signingKid() orelse "-",
    });
    var mailer = mail.Mailer.init(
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
    defer mailer.deinit();
    var cache = cache_svc.CacheService.init(allocator, io, cfg.cache_max_entries, cfg.cache_ttl_seconds);
    defer cache.deinit();

    var user_svc = user.service.UserService.init(
        &store,
        &sec,
        io,
        cfg.password_token_expiration_seconds,
        cfg.verification_token_expiration_seconds,
    );
    var task_store = task.persistence.TaskStore.init(allocator, store_env.client);
    var cron_lock_store = task.persistence.CronLockStore.init(allocator, store_env.client);
    var task_svc = task.service.TaskService.init(&task_store, io, cfg.task_max_attempts);
    var notify_store = notify.persistence.NotificationStore.init(allocator, store_env.client);
    var notify_svc = notify.service.NotificationService.init(allocator, io, &notify_store);
    var file_store = file.persistence.FileStore.init(allocator, store_env.client);
    var file_group_store = file.persistence.GroupStore.init(allocator, store_env.client);
    var file_svc = file.service.FileService.init(allocator, io, &file_store, &file_group_store, cfg.upload_dir, cfg.upload_max_bytes);
    try file_svc.ensureDir();
    var tenant_store = tenant.persistence.TenantStore.init(allocator, store_env.client);
    var tenant_svc = tenant.service.TenantService.init(allocator, io, &tenant_store);
    const default_tenant_id = try tenant_svc.ensureDefault();
    std.log.info("[tenant] default tenant ready (id={d})", .{default_tenant_id});

    var account_store = account.persistence.AccountStore.init(allocator, store_env.client);
    var account_svc = account.service.AccountService.init(allocator, io, &account_store);
    var role_store = permission.persistence.RoleStore.init(allocator, store_env.client);
    catalog_permissions.init(&role_store);
    var role_svc = permission.service.RoleService.init(allocator, io, &role_store);
    try permission_seed.seedDefaults(allocator, io, &role_store, default_tenant_id);
    var setting_store = setting.persistence.SettingStore.init(allocator, store_env.client);
    var setting_svc = setting.service.SettingService.init(allocator, io, &setting_store);
    var rule_store = rule.persistence.RuleStore.init(allocator, store_env.client);
    var rule_svc = rule.service.RuleService.init(allocator, io, &rule_store);
    var fan_store = member.persistence.FanStore.init(allocator, store_env.client);
    var member_svc = member.service.MemberService.init(allocator, io, &fan_store);
    var tag_store = member.persistence.TagStore.init(allocator, store_env.client);
    var message_store = message.persistence.MessageStore.init(allocator, store_env.client);
    var wechat_svc = message.service.WechatService.init(allocator, io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    var app_module_store = appmod.persistence.ModuleStore.init(allocator, store_env.client);
    var module_svc = appmod.service.ModuleService.init(allocator, io, &app_module_store);
    try module_svc.seedBuiltins(default_tenant_id);
    var apps_store = app_platform.persistence.AppsStore.init(allocator, store_env.client);
    var apps_svc = app_platform.service.AppsService.init(allocator, io, &apps_store);
    // builtin App 的 app-module 启停统一走 module 服务的 module 表（host_module key）。
    app_platform.service.setModuleStateOps(.{
        .ctx = &module_svc,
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
    apps_svc.task_svc = &task_svc; // manifest.events → apps.event.deliver 任务
    apps_svc.install_dir = cfg.apps_install_dir;
    var apps_data_dir_buf: [1024]u8 = undefined;
    const apps_data_dir = if (cfg.apps_data_dir.len > 0)
        cfg.apps_data_dir
    else
        try std.fmt.bufPrint(&apps_data_dir_buf, "{s}/.data", .{cfg.apps_install_dir});
    apps_svc.data_dir = apps_data_dir;
    var apps_supervisor = app_runtime.supervisor.Supervisor.init(allocator, io);
    apps_supervisor.health_interval_ms = cfg.apps_health_interval_ms;
    apps_supervisor.data_dir = apps_data_dir;
    apps_supervisor.environ = init.environ_map;
    // sidecar 回调宿主 bridge 的入口（ZWEQ_APP_HOST_BASE）：本机 loopback，
    // 不信任入站 Host 头（X-Zweq-Host 只作无 env 时的兜底）。
    const apps_host_base: ?[]u8 = std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{cfg.http_port}) catch null;
    defer if (apps_host_base) |s| allocator.free(s);
    apps_supervisor.host_base_url = apps_host_base orelse "";
    defer apps_supervisor.deinit();
    std.log.info("[module] built-in modules seeded", .{});
    var payment_store = payment.persistence.PaymentStore.init(allocator, store_env.client);
    var payment_svc = payment.service.PaymentService.init(allocator, io, &payment_store);
    // App 订阅订单的 v3 回调钩子：payment 的 processV3Plaintext 找不到充值订单时
    // 交给 apps_svc.completeOrderFromNotify（按 out_trade_no 定位 AppOrder）。
    payment_svc.extra_order_hook = .{ .ctx = &apps_svc, .on_plaintext = struct {
        fn on(ctx: *anyopaque, alloc: std.mem.Allocator, plain: []const u8) bool {
            const asvc: *app_platform.service.AppsService = @ptrCast(@alignCast(ctx));
            return asvc.completeOrderFromNotify(alloc, plain);
        }
    }.on };
    var cloud_store = cloud.persistence.CloudStore.init(allocator, store_env.client);
    var cloud_svc = cloud.service.CloudService.init(allocator, io, &cloud_store, &module_svc, cfg.cloud_remote_url);
    // 动态表元数据存储（manifest tables 注册 + 通用查询网关）。
    var dyn_table_store = cloud.persistence.DynamicTableStore.init(allocator, store_env.client);
    // Shared access_token cache（主动微信能力的地基：菜单 + 素材同步共用）.
    var token_cache = try zwechat.cache.Memory.create(allocator);
    defer allocator.destroy(token_cache);
    defer token_cache.deinit();
    var material_store = material.persistence.MaterialStore.init(allocator, store_env.client);
    var material_svc = material.service.MaterialService.init(allocator, io, &material_store, &account_svc, token_cache);
    var checkin_store = checkin.persistence.CheckinStore.init(allocator, store_env.client);
    var checkin_svc = checkin.service.CheckinService.init(allocator, io, &checkin_store);
    var lucky_draw_store = lucky_draw.persistence.DrawStore.init(allocator, store_env.client);
    var lucky_draw_svc = lucky_draw.service.DrawService.init(allocator, io, &lucky_draw_store);
    var coupon_store = coupon.persistence.CouponStore.init(allocator, store_env.client);
    var coupon_svc = coupon.service.CouponService.init(allocator, io, &coupon_store);
    var vote_store = vote.persistence.VoteStore.init(allocator, store_env.client);
    var vote_svc = vote.service.VoteService.init(allocator, io, &vote_store);
    var seckill_store = seckill.persistence.SeckillStore.init(allocator, store_env.client);
    var seckill_svc = seckill.service.SeckillService.init(allocator, io, &seckill_store);
    var member_card_store = member_card.persistence.MemberCardStore.init(allocator, store_env.client);
    var member_card_svc = member_card.service.MemberCardService.init(allocator, io, &member_card_store);
    var distribution_store = distribution.persistence.DistributionStore.init(allocator, store_env.client);
    var distribution_svc = distribution.service.DistributionService.init(allocator, io, &distribution_store);
    var menu_store = menu.persistence.MenuStore.init(allocator, store_env.client);
    var menu_svc = menu.service.MenuService.init(allocator, io, &menu_store, &account_svc, token_cache);
    var points_store = points.persistence.PointsStore.init(allocator, store_env.client);
    var points_svc = points.service.PointsService.init(allocator, io, &points_store, &fan_store);

    var audit_store = audit.persistence.AuditStore.init(allocator, store_env.client);
    var audit_svc = audit.service.AuditService.init(allocator, io, &audit_store);

    var template_store = mail_template.persistence.TemplateStore.init(allocator, store_env.client);
    var template_svc = mail_template.service.MailTemplateService.init(allocator, io, &template_store);

    var ai_store = ai.persistence.AiStore.init(allocator, store_env.client);
    var ai_svc = try ai.service.AiService.init(allocator, io, &ai_store, .{
        .key_secret = cfg.ai_key_secret,
        .daily_run_limit = cfg.ai_daily_run_limit,
    }, .{
        .user_store = &store,
        .task_store = &task_store,
        .audit_store = &audit_store,
        .tenant_store = &tenant_store,
        .ai_store = &ai_store,
        .notify_svc = &notify_svc,
    });
    defer ai_svc.deinit();

    // ── Post-init wiring: pointer fields, setters, license injection and the
    // WeChat module receiver registrations are done in services.WireServices.
    // The ReceiverCtx storage lives here because the callback engine retains
    // those addresses for the process lifetime; the helper fills them in.
    var checkin_ctx: checkin.service.ReceiverCtx = undefined;
    var lucky_draw_ctx: lucky_draw.service.ReceiverCtx = undefined;
    var coupon_ctx: coupon.service.ReceiverCtx = undefined;
    var vote_ctx: vote.service.ReceiverCtx = undefined;
    var seckill_ctx: seckill.service.ReceiverCtx = undefined;
    var member_card_ctx: member_card.service.ReceiverCtx = undefined;
    var distribution_ctx: distribution.service.ReceiverCtx = undefined;
    try services.WireServices(io, .{
        .allocator = allocator,
        .default_tenant_id = default_tenant_id,
        .account_svc = &account_svc,
        .member_svc = &member_svc,
        .tag_store = &tag_store,
        .setting_svc = &setting_svc,
        .module_svc = &module_svc,
        .cache = &cache,
        .token_cache = token_cache,
        .cloud_svc = &cloud_svc,
        .driver = store_env.asDriver(),
        .dyn_table_store = &dyn_table_store,
        .wechat_svc = &wechat_svc,
        .ai_svc = &ai_svc,
        .checkin_svc = &checkin_svc,
        .checkin_ctx = &checkin_ctx,
        .lucky_draw_svc = &lucky_draw_svc,
        .lucky_draw_ctx = &lucky_draw_ctx,
        .coupon_svc = &coupon_svc,
        .coupon_ctx = &coupon_ctx,
        .vote_svc = &vote_svc,
        .vote_ctx = &vote_ctx,
        .seckill_svc = &seckill_svc,
        .seckill_ctx = &seckill_ctx,
        .member_card_svc = &member_card_svc,
        .member_card_ctx = &member_card_ctx,
        .distribution_svc = &distribution_svc,
        .distribution_ctx = &distribution_ctx,
    });
    std.log.info("[cloud] license check: licensed={} (remote={s})", .{ cloud_svc.isLicensed(), cfg.cloud_remote_url });

    // ── ZigModu module lifecycle (Application API: scan + validate + start/stop) ──
    var app = try zigmodu.Application.init(io, allocator, "zweq", .{
        tenant.module,
        user.module,
        auth.module,
        task.module,
        file.module,
        notify.module,
        system.module,
        audit.module,
        mail_template.module,
        ai.module,
        account.module,
        permission.module,
        setting.module,
        rule.module,
        member.module,
        message.module,
        appmod.module,
        payment.module,
        app_bff.module,
        cloud.module,
        material.module,
        checkin.module,
        lucky_draw.module,
        coupon.module,
        vote.module,
        seckill.module,
        member_card.module,
        distribution.module,
        shop.module,
        menu.module,
        points.module,
        app_platform.module,
        app_runtime.module,
    }, .{});
    defer app.deinit();
    try app.start();
    defer app.stop();
    const module_count = app.modules.modules.count();

    // Host event bus（zmodu.EventRegistry）：业务发布 typed HostEvent → apps
    // 订阅者写 AppEventOutbox（durable）并立即 poll → 入队 apps.event.deliver
    // （HTTP 在 task worker）。crash 后由 dispatcher 的 apps.event_outbox
    // scheduled job 续投（docs/APP_PLATFORM.md §27）。
    const host_event_bus = try app.eventBus(app_platform.event_hub.HostEvent);
    try app_platform.event_hub.attach(app_platform.service.AppsService, host_event_bus, &apps_svc);
    apps_svc.withEventBus(host_event_bus);

    // ── Background: task dispatcher + scheduled housekeeping ──
    var cleanup_ctx = CleanupCtx{
        .io = io,
        .user_store = &store,
        .notify_store = &notify_store,
        .audit_store = &audit_store,
        .password_token_max_age = cfg.password_token_expiration_seconds,
        .verification_token_max_age = cfg.verification_token_expiration_seconds,
        .notification_max_age = 30 * 24 * 3600,
        .audit_retention_seconds = cfg.audit_retention_days * 24 * 3600,
    };
    var apps_supervisor_ctx = AppsSupervisorCtx{
        .svc = &apps_svc,
        .sup = &apps_supervisor,
        .tenant_id = default_tenant_id,
    };
    var event_outbox_ctx = EventOutboxCtx{ .svc = &apps_svc };
    var scheduled_jobs = [_]scheduled.ScheduledJob{
        .{
            .name = "tokens.cleanup",
            .interval_seconds = 3600,
            .run = jobTokensCleanup,
            .ctx = &cleanup_ctx,
        },
        .{
            .name = "notify.prune",
            .interval_seconds = 24 * 3600,
            .run = jobNotifyPrune,
            .ctx = &cleanup_ctx,
        },
        .{
            .name = "audit.prune",
            .interval_seconds = 24 * 3600,
            .run = jobAuditPrune,
            .ctx = &cleanup_ctx,
        },
        .{
            // 多实例领导选举：cron_locks 租约只让一个实例跑这个 job（见 jobAppsSupervisor）。
            .name = "apps.supervisor",
            .interval_seconds = 30,
            .run = jobAppsSupervisor,
            .ctx = &apps_supervisor_ctx,
        },
        .{
            // durable outbox poller：每秒认领到期行 → 匹配 manifest → 入队
            // apps.event.deliver。行级 CAS lease 保证多实例只投一次。
            .name = "apps.event_outbox",
            .interval_seconds = 1,
            .lock_ttl_seconds = 30,
            .run = jobAppsEventOutbox,
            .ctx = &event_outbox_ctx,
        },
        .{
            // 已终结（dispatched/skipped/failed）的 outbox 行保留 7 天。
            .name = "apps.event_outbox_prune",
            .interval_seconds = 3600,
            .run = jobAppsEventOutboxPrune,
            .ctx = &event_outbox_ctx,
        },
    };
    var scheduled_runner = scheduled.ScheduledRunner{
        .jobs = &scheduled_jobs,
        // 多副本互斥:cron job 走 cron_locks 表锁（可续租约），未注入时单进程直跑。
        .lock_store = &cron_lock_store,
    };

    var job_webhook_transport: @import("http/webhook_transport.zig").WebhookTransport = .init(io);
    const handler_registry = jobs.handlers(&mailer, &job_webhook_transport);
    var dispatcher = task.service.Dispatcher.init(
        allocator,
        io,
        &task_store,
        &handler_registry,
        cfg.task_retry_interval_seconds,
        300, // stale claim threshold (seconds)
    );
    dispatcher.scheduled = &scheduled_runner;
    try dispatcher.start();
    defer dispatcher.deinit();
    std.log.info("[task] dispatcher started ({d} handlers, {d} workers)", .{ handler_registry.len, cfg.task_workers });

    // ── Redis (optional) ──
    // Enables distributed fixed-window rate limiting across multiple zweq
    // instances. When disabled, per-IP limiting falls back to the in-process
    // token-bucket registry.
    var redis: zigmodu.data.redis.Redis = undefined;
    var redis_ptr: ?*zigmodu.data.redis.Redis = null;
    if (cfg.redis_enable) {
        // zmodu 0.43.17（#25）：配置了 password 则每条连接发 AUTH（可选 ACL 用户名），
        // db != 0 再跟 SELECT；失败分别是 RedisAuthFailed / RedisSelectFailed。
        redis = try zigmodu.data.redis.Redis.new(allocator, io, .{
            .host = cfg.redis_host,
            .port = cfg.redis_port,
            .username = if (cfg.redis_username.len > 0) cfg.redis_username else null,
            .password = if (cfg.redis_password.len > 0) cfg.redis_password else null,
            .db = cfg.redis_db,
            .pool_size = 10,
        });
        try redis.connect();
        redis_ptr = &redis;
        std.log.info("[redis] connected to {s}:{d} (db={d}, auth={s})", .{
            cfg.redis_host,
            cfg.redis_port,
            cfg.redis_db,
            if (cfg.redis_password.len > 0) "on" else "off",
        });
    }
    defer if (redis_ptr) |_| redis.deinit();

    // ── HTTP API ──
    // 三个 registry 都按上限建表：键来自 IP / openid（可轮换），无上限即内存增长向量。
    var auth_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 20, 1, mw_rate.registry_max_keys);
    defer auth_registry.deinit();
    var auth_limiter = mw_rate.PerIpLimiter{
        .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &auth_registry },
        .max = 20,
        .window_seconds = 60,
        .refill_rate = 1,
        // 认证入口（防爆破等）：后端故障按 fail-closed，宁可短暂不可用也不放行。
        .on_internal_error = .closed,
    };
    // WeChat callback flood guard (global token bucket — WeChat pushes from a
    // shared server pool, so per-IP limiting would misfire on bursts).
    var wx_limiter = try zigmodu.RateLimiter.init(allocator, "wx-callback", 1000, 20);
    defer wx_limiter.deinit();

    var user_api = user.api.UserApi(@TypeOf(user_svc)).init(&user_svc, default_tenant_id, &audit_svc);
    var auth_api = auth.api.AuthApi(@TypeOf(user_svc)).init(&user_svc, cfg.app_host, &auth_limiter, &mailer, &task_svc, &notify_svc, &audit_svc, &template_svc, default_tenant_id);
    var task_api = task.api.TaskApi(@TypeOf(task_svc), @TypeOf(user_svc)).init(&task_svc, &user_svc, &audit_svc);
    var file_api = file.api.FileApi(@TypeOf(file_svc), @TypeOf(user_svc)).init(&file_svc, &user_svc, &audit_svc, default_tenant_id);
    var notify_api = notify.api.NotificationApi(@TypeOf(notify_svc), @TypeOf(user_svc)).init(&notify_svc, &user_svc);
    var tenant_api = tenant.api.TenantApi(@TypeOf(tenant_svc), @TypeOf(user_svc)).init(&tenant_svc, &user_svc, &audit_svc);
    var account_api = account.api.AccountApi(@TypeOf(account_svc), @TypeOf(user_svc)).init(&account_svc, &user_svc, &audit_svc, default_tenant_id);
    var permission_api = permission.api.PermissionApi(@TypeOf(role_svc), @TypeOf(user_svc)).init(&role_svc, &user_svc, &audit_svc, default_tenant_id);
    var setting_api = setting.api.SettingApi(@TypeOf(setting_svc), @TypeOf(user_svc)).init(&setting_svc, &user_svc, &audit_svc, default_tenant_id);
    var rule_api = rule.api.RuleApi(@TypeOf(rule_svc), @TypeOf(user_svc)).init(&rule_svc, &user_svc, &audit_svc, default_tenant_id);
    var member_api = member.api.MemberApi(@TypeOf(member_svc), @TypeOf(user_svc)).init(&member_svc, &user_svc, &audit_svc, default_tenant_id);
    var message_api = message.api.MessageApi(@TypeOf(wechat_svc), @TypeOf(user_svc)).init(&wechat_svc, &user_svc, &audit_svc, default_tenant_id);
    var module_api = appmod.api.ModuleApi(@TypeOf(module_svc), @TypeOf(user_svc)).init(&module_svc, &user_svc, &audit_svc, default_tenant_id);
    module_api.withApps(&apps_svc);
    var payment_api = payment.api.PaymentApi(@TypeOf(payment_svc), @TypeOf(user_svc)).init(&payment_svc, &user_svc, &audit_svc, default_tenant_id, &setting_store);
    var app_bff_api = app_bff.api.AppBffApi(@TypeOf(account_svc), @TypeOf(module_svc), @TypeOf(user_svc)).init(&account_svc, &module_svc, &user_svc, default_tenant_id);
    var fan_app_api = app_bff.fan_api.FanAppApi(@TypeOf(user_svc), @TypeOf(fan_store), @TypeOf(points_svc), @TypeOf(coupon_svc), @TypeOf(lucky_draw_svc), @TypeOf(module_svc), @TypeOf(payment_svc)).init(&user_svc, &fan_store, &points_svc, &coupon_svc, &lucky_draw_svc, &module_svc, &payment_svc, default_tenant_id);
    var fan_scene_api = app_bff.fan_scene_api.FanSceneApi(@TypeOf(user_svc), @TypeOf(checkin_svc), @TypeOf(vote_svc), @TypeOf(seckill_svc), @TypeOf(member_card_svc), @TypeOf(distribution_svc), @TypeOf(module_svc)).init(&user_svc, &checkin_svc, &vote_svc, &seckill_svc, &member_card_svc, &distribution_svc, &module_svc, default_tenant_id);
    var cloud_api = cloud.api.CloudApi(@TypeOf(cloud_svc), @TypeOf(user_svc)).init(&cloud_svc, &user_svc, &audit_svc, default_tenant_id);
    var material_api = material.api.MaterialApi(@TypeOf(material_svc), @TypeOf(user_svc)).init(&material_svc, &user_svc, &audit_svc, default_tenant_id);
    var checkin_api = checkin.api.CheckinApi(@TypeOf(checkin_svc), @TypeOf(user_svc)).init(&checkin_svc, &user_svc, &audit_svc, default_tenant_id);
    var lucky_draw_api = lucky_draw.api.LuckyDrawApi(@TypeOf(lucky_draw_svc), @TypeOf(user_svc)).init(&lucky_draw_svc, &user_svc, &audit_svc, default_tenant_id);
    var coupon_api = coupon.api.CouponApi(@TypeOf(coupon_svc), @TypeOf(user_svc)).init(&coupon_svc, &user_svc, &audit_svc, default_tenant_id);
    var vote_api = vote.api.VoteApi(@TypeOf(vote_svc), @TypeOf(user_svc)).init(&vote_svc, &user_svc, &audit_svc, default_tenant_id);
    var seckill_api = seckill.api.SeckillApi(@TypeOf(seckill_svc), @TypeOf(user_svc)).init(&seckill_svc, &user_svc, &audit_svc, default_tenant_id);
    var member_card_api = member_card.api.MemberCardApi(@TypeOf(member_card_svc), @TypeOf(user_svc)).init(&member_card_svc, &user_svc, &audit_svc, default_tenant_id);
    var distribution_api = distribution.api.DistributionApi(@TypeOf(distribution_svc), @TypeOf(user_svc)).init(&distribution_svc, &user_svc, &audit_svc, default_tenant_id);
    var shop_store = shop.persistence.ShopStore.init(allocator, store_env.client);
    var shop_svc = shop.service.ShopService.init(allocator, io, &shop_store);
    shop_svc.dist_svc = &distribution_svc; // 订单支付 → 分销三级分佣
    shop_svc.member_svc = &member_card_svc; // 支付 → 会员积分累计
    // 下单优惠券核销走 coupon_svc.redeemOnOrder（service 事务内窄出口，见
    // docs/ARCHITECTURE.md「模块依赖与边界」）；邀请达标发券：
    shop_svc.coupon_svc = &coupon_svc;
    shop_svc.payment_svc = &payment_svc; // 余额支付扣钱包
    shop_svc.fan_store = &fan_store; // openid → fan_id
    shop_svc.task_svc = &task_svc; // webhook 投递经持久任务队列(webhook.deliver)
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
                    const dist_mod = @import("apps/distribution/service.zig");
                    const dsvc: *dist_mod.DistributionService = @ptrCast(@alignCast(ds));
                    _ = dsvc.distribute(e.tenant_id, e.account_id, o.openid, pay_amount_cents) catch |err| {
                        std.log.err("[distribution] order.paid 分佣失败 order_id={d} err={s}", .{ e.order_id, @errorName(err) });
                    };
                }
                // 会员积分累计（1 元 = 1 积分）。
                if (s.member_svc) |ms| {
                    const mc_mod = @import("apps/member_card/service.zig");
                    const msvc: *mc_mod.MemberCardService = @ptrCast(@alignCast(ms));
                    _ = msvc.adjust(e.tenant_id, e.account_id, o.openid, @divTrunc(pay_amount_cents, 100)) catch |err| {
                        std.log.err("[member_card] order.paid 积分累计失败 order_id={d} err={s}", .{ e.order_id, @errorName(err) });
                    };
                }
                // Webhook 推送（事件开放出口；经 task_svc 入队 webhook.deliver）。
                s.dispatchWebhooks("order.paid", e.tenant_id, e.account_id, e.order_id);
            }
        };
        OrderPaidCtx.shop_ref = &shop_svc;
        order_paid_bus.subscribe(OrderPaidCtx.onPaid) catch |err| {
            std.log.err("[shop] order_paid_bus 订阅失败,支付后分佣/积分/webhook 均不会触发: {s}", .{@errorName(err)});
        };
        shop_svc.order_paid_bus = &order_paid_bus;
        // 生命周期：bus 随主循环存活（栈变量，作用域到 main 结束）——需提升到函数级。
        // 此处用堆分配避免悬挂。ReleaseFast 下 `unreachable` 是 UB，OOM 用 panic 报告。
        const heap_bus = allocator.create(OrderPaidBus) catch @panic("order_paid_bus: out of memory");
        heap_bus.* = order_paid_bus;
        shop_svc.order_paid_bus = heap_bus;
    }
    var shop_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 30, 1, mw_rate.registry_max_keys);
    defer shop_registry.deinit();
    var shop_limiter = mw_rate.PerIpLimiter{
        .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &shop_registry },
        .max = 30,
        .window_seconds = 60,
        .refill_rate = 1,
        // C 端下单属经济接口：后端故障按 fail-open 放行并 log.warn，保可用性。
        .on_internal_error = .open,
    };
    // App 代理限流（per-IP）：app_proxy 是全局中间件（未匹配路由），不走 v1 scope 的 limiter。
    var apps_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 30, 1, mw_rate.registry_max_keys);
    defer apps_registry.deinit();
    var apps_limiter = mw_rate.PerIpLimiter{
        .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &apps_registry },
        .max = 120,
        .window_seconds = 60,
        .refill_rate = 2,
        .on_internal_error = .open,
    };
    // C 端 fan 经济接口 per-openid 限流（挂载点见下方 fan_limited scope）。
    // 与 auth/shop 共用 Redis/registry 后端选择；阈值表为文件级 fan_econ_rules。
    var fan_registry = zigmodu.RateLimiterRegistry.initWithCapacity(allocator, 10, 1, mw_rate.registry_max_keys);
    defer fan_registry.deinit();
    var fan_openid_limiter = mw_rate.PerOpenidLimiter{
        .backend = if (redis_ptr) |r| .{ .redis = r } else .{ .registry = &fan_registry },
        .sec = &sec,
        .rules = &fan_econ_rules,
    };
    var shop_api = shop.api.ShopApi(@TypeOf(shop_svc), @TypeOf(user_svc)).init(&shop_svc, &user_svc, &audit_svc, default_tenant_id, &shop_limiter, &fan_store, &setting_store, cfg.shop_order_timeout);
    var menu_api = menu.api.MenuApi(@TypeOf(menu_svc), @TypeOf(user_svc)).init(&menu_svc, &user_svc, &audit_svc, default_tenant_id);
    var points_api = points.api.PointsApi(@TypeOf(points_svc), @TypeOf(user_svc)).init(&points_svc, &user_svc, &audit_svc, default_tenant_id);
    var apps_api = app_runtime.api.AppsApi(@TypeOf(apps_svc)).init(&apps_svc, default_tenant_id);
    apps_api.withSupervisor(&apps_supervisor);
    apps_api.withAudit(&audit_svc);
    apps_api.withPayment(&payment_svc, &setting_store);
    apps_api.withBaseUrlPolicy(cfg.apps_allow_private_base_url);
    apps_api.withPermissionStore(&role_store);
    // G2 App Bridge v2 能力依赖：user.get / member.fan / task.enqueue。
    app_runtime.bridge.setUserService(&user_svc);
    app_runtime.bridge.setFanStore(&fan_store);
    app_runtime.bridge.setFanLoginIssuer(&sec);
    app_runtime.bridge.setTaskService(&task_svc);
    // G2 App Bridge v3 只读能力依赖：payment.wallet / coupon.userlist /
    // member_card.view / distribution.get（generic setter，bridge 不 import
    // 这些模块，避免 module 依赖环）。
    app_runtime.bridge.setPaymentService(&payment_svc);
    app_runtime.bridge.setCouponService(&coupon_svc);
    app_runtime.bridge.setMemberCardService(&member_card_svc);
    app_runtime.bridge.setDistributionService(&distribution_svc);
    // App sidecar 自动拉起已改由 scheduled job「apps.supervisor」负责（带 cron_locks 领导锁）。
    var audit_api = audit.api.AuditApi(@TypeOf(audit_svc), @TypeOf(user_svc)).init(&audit_svc, &user_svc);
    var mail_template_api = mail_template.api.MailTemplateApi(@TypeOf(template_svc), @TypeOf(user_svc)).init(&template_svc, &user_svc);
    var ai_api = ai.api.AiApi(@TypeOf(ai_svc), @TypeOf(user_svc)).init(&ai_svc, &user_svc);
    var system_api = system.api.SystemApi(@TypeOf(cache), @TypeOf(task_svc)).init(
        &cache,
        &task_svc,
        &user_svc,
        &store,
        &file_store,
        &notify_store,
        &tenant_store,
        io,
        zigmodu.time.wallClockSeconds(io),
        @tagName(kind),
        cfg.smtp_host.len > 0,
        cfg.mail_console,
        module_count,
    );

    var server = zigmodu.http.Server.initWithConfig(io, allocator, .{
        .port = cfg.http_port,
        .name = "zweq",
        .max_body_size = cfg.upload_max_bytes + 64 * 1024,
        // 连接背压：超限连接立即 503（.unavailable），防 accept 洪泛。
        .max_connections = cfg.http_max_connections,
        .over_limit_response = .unavailable,
        // 单请求总预算：connFiber 据此武装 ctx.deadline_ms（0 = 无界），
        // 经 request_budget 闸门 + db.zig 的桥（opt-in）传进 zent 存储层。
        .request_timeout_ms = cfg.http_request_timeout_ms,
    });
    defer server.deinit();
    // 传输层错误（400/408/413/431/503，路由前由框架写回）统一成 ruoyi 信封。
    zigmodu.http.setTransportErrorRenderer(envelope_mw.ruoyiTransportError);

    const origins = try parseCorsOrigins(allocator, cfg.cors_origins);
    defer allocator.free(origins);

    var access_log = access_log_mod.AccessLog.init(allocator, 4096);
    defer access_log.deinit();
    var metrics = metrics_mod.Metrics.init(io);
    // Dispatcher 先于本函数栈创建,其 defer deinit 晚于 server 停止,
    // HTTP 处理期内始终存活;仅借出计数器读指针,无所有权转移。
    metrics.dispatcher = &dispatcher;
    // 数据库连接池指标:StoreEnv 是泛型类型,metrics 侧不感知其 comptime
    // 参数,这里静态持有 store_env 指针并提供快照函数——每次 /metrics
    // 抓取时现调 poolStats()。store_env 的 defer deinit 在 main 返回时才
    // 执行,晚于 server 停止,抓取期内指针有效。
    const PoolStatsSource = struct {
        var env: @TypeOf(&store_env) = undefined;
        fn snapshot() ?db_mod.PoolStats {
            return env.poolStats();
        }
        /// zent 池指标桥：渲染 `zent_pool_*` 文本（借出等待直方图等）。
        fn writePool(w: *std.Io.Writer) anyerror!void {
            return env.writePoolPrometheus(w);
        }
    };
    PoolStatsSource.env = &store_env;
    metrics.pool_stats_fn = PoolStatsSource.snapshot;
    metrics.pool_prometheus_fn = PoolStatsSource.writePool;
    // 请求级追踪（opt-in）：未配 ZWEQ_OTLP_ENDPOINT 时 enabled()=false，中间件直通。
    var tracing = try tracing_mw.Tracing.init(allocator, io, .{
        .endpoint = cfg.otlp_endpoint,
        .service_name = cfg.otlp_service_name,
        .service_version = cfg.otlp_service_version,
        .deployment_environment = cfg.otlp_deployment_env,
        .headers_csv = cfg.otlp_headers,
        .sample_ratio = cfg.otlp_sample_ratio,
        .max_pending = 1024,
    });
    defer tracing.deinit();
    if (tracing.enabled()) {
        std.log.info("[trace] OTLP 导出已启用: {s} (service={s}, ratio={d:.2})", .{ cfg.otlp_endpoint, cfg.otlp_service_name, tracing.sample_ratio });
    }
    try server.addMiddleware(panic_hook.recordRequestContext());
    try server.addMiddleware(tracing.middleware());
    try server.addMiddleware(real_ip_mod.realIp());
    try server.addMiddleware(request_log_mod.requestLog());
    try server.addMiddleware(metrics.middleware());
    try server.addMiddleware(try sec_headers.securityHeaders());
    try server.addMiddleware(envelope_mw.ruoyiEnvelope());
    // 容量类 DB 错误 → 503（见 middleware/db_error.zig）；挂在预算闸门外面，
    // 让「预算耗尽 → 408」优先。
    try server.addMiddleware(db_error.dbErrorGate());
    try server.addMiddleware(request_budget.budgetGate(cfg.request_budget_enabled));
    try server.addMiddleware(access_log.middleware());
    try server.addMiddleware(try zigmodu.http.http_middleware.cors(.{ .allow_origins = origins }));
    try server.addMiddleware(license_mw.licenseGate(&cloud_svc));

    var slot: zigmodu.http.CatalogSlot = .{};
    defer slot.deinit();

    const jwt_auth_mw = try zigmodu.http.http_middleware.jwtAuthFromCatalogWithPermissions(
        &sec.module,
        &slot,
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
    try server.addMiddleware(app_proxy_mw.appPublicJwtBypass(jwt_auth_mw, &apps_svc, default_tenant_id));
    try server.addMiddleware(try zigmodu.http.http_middleware.permissionGateWith(&slot, .{ .mode = .rbac }));
    try server.addMiddleware(mw.tokenVersionGuard(&sec, &store));
    // Caddy 式 builtin App 订阅闸门（shop.content/shop.catalog）：未订阅 → 402。
    // 必须在 module gate 之前：订阅通过后才轮到模块停用 403。
    try server.addMiddleware(app_subscription_mw.builtinSubscriptionGate(&slot, &apps_svc, default_tenant_id));
    // 租户级模块闸门（P0）：路由目录里的 module 归属 → 查 AppModule.status。
    // 必须在 JWT 之后（tenant 来自 JWT 的 aud attr）。
    try server.addMiddleware(module_gate_mw.moduleGate(&slot, &module_svc, default_tenant_id));
    // App 反向代理：/api/v1/apps/{slug}/x/{rest} → sidecar（订阅闸门 + 身份头 + HMAC）。
    try server.addMiddleware(app_proxy_mw.appProxy(&apps_svc, default_tenant_id, cfg.apps_allow_private_base_url, &apps_limiter));
    defer app_proxy_mw.deinitCache(allocator);

    var app_state: void = {};
    var router = zigmodu.http.Router(void).init(io, allocator, &server, &app_state);
    defer router.deinit();
    var v1_scope = router.scope("/api/v1");
    var auth_limited = try v1_scope.use(mw_rate.perIpRateLimit(&auth_limiter));
    try auth_limited.mount(auth.api.AuthApi(@TypeOf(user_svc)), &auth_api);
    try v1_scope.mount(user.api.UserApi(@TypeOf(user_svc)), &user_api);

    try v1_scope.mount(task.api.TaskApi(@TypeOf(task_svc), @TypeOf(user_svc)), &task_api);
    try v1_scope.mount(file.api.FileApi(@TypeOf(file_svc), @TypeOf(user_svc)), &file_api);
    try v1_scope.mount(notify.api.NotificationApi(@TypeOf(notify_svc), @TypeOf(user_svc)), &notify_api);
    try v1_scope.mount(tenant.api.TenantApi(@TypeOf(tenant_svc), @TypeOf(user_svc)), &tenant_api);
    try v1_scope.mount(account.api.AccountApi(@TypeOf(account_svc), @TypeOf(user_svc)), &account_api);
    try v1_scope.mount(permission.api.PermissionApi(@TypeOf(role_svc), @TypeOf(user_svc)), &permission_api);
    try v1_scope.mount(setting.api.SettingApi(@TypeOf(setting_svc), @TypeOf(user_svc)), &setting_api);
    try v1_scope.mount(rule.api.RuleApi(@TypeOf(rule_svc), @TypeOf(user_svc)), &rule_api);
    try v1_scope.mount(member.api.MemberApi(@TypeOf(member_svc), @TypeOf(user_svc)), &member_api);
    try v1_scope.mount(message.api.MessageApi(@TypeOf(wechat_svc), @TypeOf(user_svc)), &message_api);
    try v1_scope.mount(appmod.api.ModuleApi(@TypeOf(module_svc), @TypeOf(user_svc)), &module_api);
    try v1_scope.mount(payment.api.PaymentApi(@TypeOf(payment_svc), @TypeOf(user_svc)), &payment_api);
    try v1_scope.mount(app_bff.api.AppBffApi(@TypeOf(account_svc), @TypeOf(module_svc), @TypeOf(user_svc)), &app_bff_api);
    // fan 端 BFF 挂 per-openid 限流：只约束 fan_econ_rules 表内的 8 个经济端点，
    // 两个模块下的其他 fan 路由（资料/列表等）不受影响。
    var fan_limited = try v1_scope.use(mw_rate.perOpenidRateLimit(&fan_openid_limiter));
    try fan_limited.mount(app_bff.fan_api.FanAppApi(@TypeOf(user_svc), @TypeOf(fan_store), @TypeOf(points_svc), @TypeOf(coupon_svc), @TypeOf(lucky_draw_svc), @TypeOf(module_svc), @TypeOf(payment_svc)), &fan_app_api);
    try fan_limited.mount(app_bff.fan_scene_api.FanSceneApi(@TypeOf(user_svc), @TypeOf(checkin_svc), @TypeOf(vote_svc), @TypeOf(seckill_svc), @TypeOf(member_card_svc), @TypeOf(distribution_svc), @TypeOf(module_svc)), &fan_scene_api);
    try v1_scope.mount(cloud.api.CloudApi(@TypeOf(cloud_svc), @TypeOf(user_svc)), &cloud_api);
    try v1_scope.mount(material.api.MaterialApi(@TypeOf(material_svc), @TypeOf(user_svc)), &material_api);
    try v1_scope.mount(checkin.api.CheckinApi(@TypeOf(checkin_svc), @TypeOf(user_svc)), &checkin_api);
    try v1_scope.mount(lucky_draw.api.LuckyDrawApi(@TypeOf(lucky_draw_svc), @TypeOf(user_svc)), &lucky_draw_api);
    try v1_scope.mount(coupon.api.CouponApi(@TypeOf(coupon_svc), @TypeOf(user_svc)), &coupon_api);
    try v1_scope.mount(vote.api.VoteApi(@TypeOf(vote_svc), @TypeOf(user_svc)), &vote_api);
    try v1_scope.mount(seckill.api.SeckillApi(@TypeOf(seckill_svc), @TypeOf(user_svc)), &seckill_api);
    try v1_scope.mount(member_card.api.MemberCardApi(@TypeOf(member_card_svc), @TypeOf(user_svc)), &member_card_api);
    try v1_scope.mount(distribution.api.DistributionApi(@TypeOf(distribution_svc), @TypeOf(user_svc)), &distribution_api);
    var shop_limited = try v1_scope.use(mw_rate.perIpRateLimit(&shop_limiter));
    try shop_limited.mount(shop.api.ShopApi(@TypeOf(shop_svc), @TypeOf(user_svc)), &shop_api);
    try v1_scope.mount(menu.api.MenuApi(@TypeOf(menu_svc), @TypeOf(user_svc)), &menu_api);
    try v1_scope.mount(points.api.PointsApi(@TypeOf(points_svc), @TypeOf(user_svc)), &points_api);
    try v1_scope.mount(app_runtime.api.AppsApi(@TypeOf(apps_svc)), &apps_api);
    try v1_scope.mount(audit.api.AuditApi(@TypeOf(audit_svc), @TypeOf(user_svc)), &audit_api);
    try v1_scope.mount(mail_template.api.MailTemplateApi(@TypeOf(template_svc), @TypeOf(user_svc)), &mail_template_api);
    try v1_scope.mount(ai.api.AiApi(@TypeOf(ai_svc), @TypeOf(user_svc)), &ai_api);
    try v1_scope.mount(system.api.SystemApi(@TypeOf(cache), @TypeOf(task_svc)), &system_api);

    // 微信服务器回调：公开路由，签名校验在 service 内。全局限流防洪水。
    var wx_scope = router.scope("/wx");
    var wx_limited = try wx_scope.use(zigmodu.http.rateLimitMiddleware(&wx_limiter));
    try wx_limited.mount(message.api.MessageApi(@TypeOf(wechat_svc), @TypeOf(user_svc)).Wx, &message_api);

    slot.set(try router.finish());

    // OpenAPI/Swagger/Scalar docs: READ-ONLY public routes generated from the
    // route catalog. Registered via `server.addRoute` (same pattern as the
    // health/metrics probes) because the catalog is already finalized above and
    // `openApiRoutes` returns a runtime `[3]RouteSpec` tuple that cannot be fed
    // to the comptime `Scoped.mount`. The three 1-arg handlers below are exactly
    // what `openApiRoutes` wraps, and the runtime OpenAPI store is seeded here.
    // The auth middleware already skips these paths (`skip_prefixes` includes
    // "openapi.json", "docs", "scalar").
    try server.addRoute(.{
        .method = .GET,
        .path = "openapi.json",
        .handler = try zigmodu.http.openApiFromCatalog(&slot, .{
            .title = "zweq",
            .version = "0.1.0",
            .description = "zweq ComptimeRouter catalog (live)",
        }),
    });
    try server.addRoute(.{
        .method = .GET,
        .path = "docs",
        .handler = zigmodu.http.swaggerUiHandler("openapi.json"),
    });
    try server.addRoute(.{
        .method = .GET,
        .path = "scalar",
        .handler = zigmodu.http.scalarUiHandler("openapi.json"),
    });

    // Health: liveness at the server root (probe convention) and readiness
    // under the API prefix (checks the data store).
    const Ready = struct {
        var user_store_ref: *user.persistence.UserStore = undefined;
    };
    Ready.user_store_ref = &store;
    try server.addRoute(.{
        .method = .GET,
        .path = "health/live",
        .handler = struct {
            fn handle(ctx: *zigmodu.http.Context) !void {
                try ctx.okValue(.{ .status = "UP" });
            }
        }.handle,
    });
    try server.addRoute(.{
        .method = .GET,
        .path = "api/v1/health/live",
        .handler = struct {
            fn handle(ctx: *zigmodu.http.Context) !void {
                try ctx.okValue(.{ .status = "UP" });
            }
        }.handle,
    });
    try server.addRoute(.{
        .method = .GET,
        .path = "api/v1/health/ready",
        .handler = struct {
            fn handle(ctx: *zigmodu.http.Context) !void {
                var probe = Ready.user_store_ref.listUsers(1, 1, null, null, null, false) catch {
                    try ctx.sendErrorResponse(503, 503, "数据库不可用");
                    return;
                };
                // 探针只为「能不能读库」，结果必须用 **store 分配器**释放：行与切片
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
    MetricsRoute.metrics_ref = &metrics;
    MetricsRoute.allow_ips = cfg.metrics_allow_ips;
    try server.addRoute(.{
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
            // 行由 **store 的进程分配器** dup 出来（persistence.dup），必须用同一个
            // 分配器释放；用 a（ctx.allocator = 连接 arena）释放是 no-op → 每次回调
            // 泄漏 key+value（e2e 停机泄漏门禁抓到）。
            defer row.free(settings.allocator);
            if (row.value.len == 0) return null;
            return a.dupe(u8, row.value) catch null;
        }
    };
    PayNotify.svc = &payment_svc;
    PayNotify.settings = &setting_store;
    try server.addRoute(.{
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
                        // 同 settingDup：行归 store 分配器所有，不能用连接 arena 释放。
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

    // Static hosting: serve the built SPA from web/dist (single binary full stack).
    // A server-level middleware short-circuits routing for non-API GET paths.
    if (cfg.static_dir.len > 0) {
        StaticCtx.dir = cfg.static_dir;
        uploads_dir = cfg.upload_dir;
        try server.addMiddleware(uploadsStaticMiddleware());
        try server.addMiddleware(staticMiddleware());
        std.log.info("[static] serving SPA from {s}", .{cfg.static_dir});
    }

    std.log.info("zweq listening on http://127.0.0.1:{d} (admin CLI: zig build admin -- --help)", .{cfg.http_port});

    // 优雅关闭:SIGINT/SIGTERM → 停止 accept → 排空在途请求 → 停 modules。
    const sig = std.posix.Sigaction{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &sig, null);
    std.posix.sigaction(std.posix.SIG.TERM, &sig, null);

    const ServerThread = struct {
        fn run(s: *zigmodu.http.Server) !void {
            try s.start(); // 阻塞;stop() 后返回(内部 await 在途请求)
        }
    };
    const server_handle = try std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, ServerThread.run, .{&server});
    // `join` 是消费性操作：join 过的 pthread_t 立即失效，重复 join 会以 ESRCH 触发
    // `std.Thread.join` 内部的 `unreachable`（每次停机必 panic）。下面的显式 join 与
    // 这个 defer 兜底必须互斥，标志保证任何路径下只 join 一次。
    var server_joined = false;
    defer if (!server_joined) server_handle.join();

    const poll = std.posix.timespec{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
    var last_license_check = zigmodu.time.wallClockSeconds(io);
    var last_rate_reap = last_license_check;
    var last_pool_maintain = last_license_check;
    var last_trace_flush = last_license_check;
    while (!ShutdownFlag.requested.load(.acquire)) {
        _ = std.c.nanosleep(&poll, null);
        // 远端模式下每 24h 重新校验站点授权码（fail-closed）。
        if (cfg.cloud_remote_url.len > 0) {
            const now = zigmodu.time.wallClockSeconds(io);
            if (now - last_license_check >= 24 * 3600) {
                cloud_svc.checkSiteLicense();
                last_license_check = now;
                std.log.info("[cloud] periodic license check: licensed={}", .{cloud_svc.isLicensed()});
            }
        }
        // 每 5 分钟回收限流桶里的空闲键，让 `registry_max_keys` 上界只在真被刷 key
        // 时才起作用（正常流量下桶数远低于上界，不会被 LRU 淘汰掉活跃客户端）。
        const reap_now = zigmodu.time.wallClockSeconds(io);
        if (reap_now - last_rate_reap >= 300) {
            last_rate_reap = reap_now;
            mw_rate.reapIdle(&.{ &auth_registry, &shop_registry, &fan_registry, &apps_registry });
        }
        // 每分钟做一次池自维护：ping 空闲连接 + 按 max_idle_secs 回收久置的
        // （zent 池没有后台 reaper，BEST_PRACTICES §5f 要求调用方自己起定时器）。
        // 池是进程内的，每个实例各做各的——不走 cron 锁。
        if (reap_now - last_pool_maintain >= 60) {
            last_pool_maintain = reap_now;
            store_env.maintainPool();
        }
        // 追踪 span 攒批导出（不在请求路径上发网络请求）。
        if (tracing.enabled() and reap_now - last_trace_flush >= cfg.trace_flush_seconds) {
            last_trace_flush = reap_now;
            tracing.flush();
        }
    }
    std.log.info("shutdown signal received, draining in-flight requests...", .{});
    server.stop();
    server_handle.join();
    server_joined = true; // 已 join，defer 兜底不再重复 join
    std.log.info("server stopped gracefully", .{});
    // 在途请求已排空：把最后一批 span 推出去（defer tracing.deinit() 只释放不导出）。
    tracing.flush();

    // 订单支付总线是按进程生命周期堆分配的（见上面 `heap_bus` 的说明）。这里在
    // 在途请求已排空、模块停机尚未开始（`defer app.deinit()` 在 main 返回后才跑）
    // 的时刻释放并清空引用：此刻已无请求会发布事件，之后的任何路径看到的都是 null
    // 而不是悬垂指针，调试分配器也不会在每次停机时打泄漏报告。
    if (shop_svc.order_paid_bus) |bus| {
        bus.deinit();
        allocator.destroy(bus);
        shop_svc.order_paid_bus = null;
    }
    // 宿主事件 bus 的静态 listener 槽与 service 引用：在 registry 销毁前清掉。
    apps_svc.event_bus = null;
    app_platform.event_hub.detach(app_platform.service.AppsService);
}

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

// ── Static hosting (single-binary SPA) ──────────────────────────────────

const StaticCtx = struct {
    var dir: []const u8 = "web/dist";
};

/// Upload directory, populated at startup so the public `/uploads/*` static
/// middleware can read it without capturing a stack pointer.
var uploads_dir: []const u8 = "uploads";

/// Map a file extension to a Content-Type.
fn staticContentType(rel: []const u8) []const u8 {
    const ext = std.fs.path.extension(rel);
    if (std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".json")) return "application/json";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".webp")) return "image/webp";
    if (std.mem.eql(u8, ext, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, ext, ".woff2")) return "font/woff2";
    if (std.mem.eql(u8, ext, ".woff")) return "font/woff";
    if (std.mem.eql(u8, ext, ".ttf")) return "font/ttf";
    if (std.mem.eql(u8, ext, ".map")) return "application/json";
    return "application/octet-stream";
}

/// Serve one file under the static dir as the HTTP response body.
fn serveStaticFile(ctx: *zigmodu.http.Context, io: std.Io, rel: []const u8) !bool {
    const full = try std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ StaticCtx.dir, rel });
    defer ctx.allocator.free(full);

    var f = std.Io.Dir.cwd().openFile(io, full, .{}) catch |err| {
        std.log.warn("[static] open {s}: {s}", .{ full, @errorName(err) });
        return false;
    };
    defer f.close(io);

    var body = std.ArrayList(u8).empty;
    defer body.deinit(ctx.allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{buf[0..]}) catch |err| {
            // Zig 0.17: EOF surfaces as error.EndOfStream, not n==0.
            if (err == error.EndOfStream) break;
            std.log.warn("[static] read {s}: {s}", .{ full, @errorName(err) });
            return false;
        };
        if (n == 0) break;
        try body.appendSlice(ctx.allocator, buf[0..n]);
        if (body.items.len > 32 * 1024 * 1024) {
            try ctx.sendErrorResponse(413, 413, "File too large");
            return true;
        }
    }
    // Use the proven ctx.text() response path, then override Content-Type.
    try ctx.text(200, body.items);
    try ctx.setHeader("Content-Type", staticContentType(rel));
    return true;
}

/// Server-level middleware: serve the SPA from the static dir and short-circuit
/// routing (no `next`) for non-API paths. API / WeChat / health paths pass
/// through to the router.
fn staticMiddleware() zigmodu.http.Middleware {
    return .{
        .func = struct {
            fn handle(ctx: *zigmodu.http.Context, next: zigmodu.http.HandlerFn, _: ?*anyopaque) anyerror!void {
                if (ctx.method != .GET) return next(ctx);
                const raw = ctx.raw_path;
                // `ctx.path` is query-stripped with a leading slash; match the
                // OpenAPI docs paths exactly so they reach the router instead of
                // being served the SPA fallback.
                if (std.mem.startsWith(u8, raw, "/api") or std.mem.startsWith(u8, raw, "/wx") or
                    std.mem.startsWith(u8, raw, "/health") or std.mem.startsWith(u8, raw, "/metrics") or
                    std.mem.eql(u8, ctx.path, "/openapi.json") or std.mem.eql(u8, ctx.path, "/docs") or
                    std.mem.eql(u8, ctx.path, "/scalar"))
                {
                    return next(ctx);
                }
                const io = ctx.io orelse return next(ctx);
                var rel = raw;
                while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
                if (rel.len == 0) rel = "index.html";
                // Path traversal guard.
                if (std.mem.indexOf(u8, rel, "..") != null or std.mem.indexOf(u8, rel, "\\") != null) {
                    try ctx.sendErrorResponse(400, 400, "Bad path");
                    return;
                }
                if (try serveStaticFile(ctx, io, rel)) return;
                // Missing file: assets 404; SPA routes fall back to index.html.
                if (std.mem.startsWith(u8, rel, "static/")) {
                    try ctx.sendErrorResponse(404, 404, "Not Found");
                    return;
                }
                _ = try serveStaticFile(ctx, io, "index.html");
                if (!ctx.responded) return next(ctx);
            }
        }.handle,
    };
}

/// Serve uploaded files from the upload directory under `/uploads/*` as
/// inline content (so `<img src>` works). Intentionally public — the JWT
/// middleware skips the `uploads` prefix — and path-traversal guarded.
fn uploadsStaticMiddleware() zigmodu.http.Middleware {
    return .{
        .func = struct {
            fn handle(ctx: *zigmodu.http.Context, next: zigmodu.http.HandlerFn, _: ?*anyopaque) anyerror!void {
                if (ctx.method != .GET) return next(ctx);
                const raw = ctx.raw_path;
                if (!std.mem.startsWith(u8, raw, "/uploads/")) return next(ctx);
                const io = ctx.io orelse return next(ctx);
                const rel = raw["/uploads/".len..];
                if (std.mem.indexOf(u8, rel, "..") != null or std.mem.indexOf(u8, rel, "\\") != null) {
                    try ctx.sendErrorResponse(400, 400, "Bad path");
                    return;
                }
                const full = try std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ uploads_dir, rel });
                defer ctx.allocator.free(full);
                var f = std.Io.Dir.cwd().openFile(io, full, .{}) catch {
                    try ctx.sendErrorResponse(404, 404, "Not Found");
                    return;
                };
                defer f.close(io);

                var body = std.ArrayList(u8).empty;
                defer body.deinit(ctx.allocator);
                var buf: [8192]u8 = undefined;
                while (true) {
                    const n = f.readStreaming(io, &.{buf[0..]}) catch |err| {
                        if (err == error.EndOfStream) break;
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    if (n == 0) break;
                    try body.appendSlice(ctx.allocator, buf[0..n]);
                    if (body.items.len > 50 * 1024 * 1024) {
                        try ctx.sendErrorResponse(413, 413, "File too large");
                        return;
                    }
                }
                try ctx.text(200, body.items);
                try ctx.setHeader("Content-Type", staticContentType(rel));
                try ctx.setHeader("Cache-Control", "public, max-age=31536000, immutable");
            }
        }.handle,
    };
}
