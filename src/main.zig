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
const config_mod = @import("config.zig");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");
const mw_rate = @import("middleware_rate_limit.zig");
const jobs = @import("jobs.zig");
const wiring_services = @import("wiring_services.zig");
const wechat_log_mod = @import("services_wechat_log.zig");
const wiring_http = @import("wiring_http.zig");
const wiring_scheduled = @import("wiring_scheduled.zig");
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
/// 请求上下文感知的 panic 钩子：zmodu.panicHook —— panic 前把当事请求 METHOD /path 打到 stderr。
/// zmodu 0.43.21 已改用 std.debug.lockStderr（0.17 可用）且 server 自己记录请求上下文；
/// 早先的本地复刻（middleware_panic_hook.zig）因此删除。
pub const panic = zigmodu.panicHook;

/// Set by SIGINT/SIGTERM so the main thread can stop the server gracefully.
const ShutdownFlag = struct {
    var requested = std.atomic.Value(bool).init(false);
};

fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    ShutdownFlag.requested.store(true, .release);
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
    // 高并发连接 fiber：std.heap.smp_allocator 替代 init.gpa（GPA 锁竞争；zmodu harden `allocator` advisory）。
    const allocator = std.heap.smp_allocator;
    const io = init.io;

    const cfg = config_mod.Config.fromEnv(init.environ_map);
    // 生产（PostgreSQL 或 ZWEQ_ENV=production）fail-closed：JWT 密钥与
    // CORS 白名单都必须显式配置，且密钥不能仍是默认占位值或过短(<16)——
    // 可猜测的签名密钥等于认证旁路。任一不满足即拒绝启动；逐项诊断走
    // zigmodu Preflight（报告见日志）。
    const prod_like = std.mem.eql(u8, cfg.db_driver, "postgres") or
        std.mem.eql(u8, cfg.zweq_env, "production");
    // 仅在 ZWEQ_WECHAT_API_BASE 显式设为非官方地址时启用（测试/故障注入 mock）。
    // 生产形态下拒绝覆盖：把微信外呼指到内网地址（SSRF 面）不应只是一个环境变量的事。
    if (!std.mem.eql(u8, cfg.wechat_api_base, "https://api.weixin.qq.com") and cfg.wechat_api_base.len > 0) {
        if (prod_like) {
            std.log.err("生产形态（postgres/ZWEQ_ENV=production）禁止设置 ZWEQ_WECHAT_API_BASE（收到 {s}）：仅本机 mock/测试可用", .{cfg.wechat_api_base});
            return error.WechatApiBaseForbiddenInProduction;
        }
        // 非生产也要是合法 http(s) URL（防止空的/畸形 base 拼出意外地址）。
        if (!@import("http/url_guard.zig").isHttpUrl(cfg.wechat_api_base)) {
            std.log.err("ZWEQ_WECHAT_API_BASE 不是合法 http(s) URL: {s}", .{cfg.wechat_api_base});
            return error.InvalidWechatApiBase;
        }
    }
    wechat_log_mod.installUriModifier(cfg.wechat_api_base);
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
    // store/service 构造、互相注入与 WireServices 都在 wiring_services.zig。
    var svc_state: wiring_services.State = undefined;
    try svc_state.init(.{
        .allocator = allocator,
        .io = io,
        .cfg = &cfg,
        .environ_map = init.environ_map,
        .store_env = &store_env,
    });
    defer svc_state.deinit(allocator);

    // ── ZigModu module lifecycle (Application API: scan + validate + start/stop) ──
    // zmodu 0.45.0：Application.init 现在在 comptime 跑 ModuleGraph.validateOrFail；33 模块的图
    // 超过 Zig 默认 1000 分支求值配额（analyze 未 @setEvalBranchQuota）。用文档化的逃生舱
    // buildUnchecked：运行时 validateModules 仍会跑（validate_on_start 默认 true），CI 另有
    // zmodu verify/doctor 覆盖模块图。
    var app_builder = zigmodu.ApplicationBuilder.init(allocator, io);
    defer app_builder.deinit();
    _ = app_builder.withName("zweq");
    var app = try app_builder.buildUnchecked(.{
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
    });
    defer app.deinit();
    try app.start();
    defer app.stop();
    const module_count = app.modules.modules.count();

    // Host event bus（zmodu.EventRegistry）：业务发布 typed HostEvent → apps
    // 订阅者写 AppEventOutbox（durable）并立即 poll → 入队 apps.event.deliver
    // （HTTP 在 task worker）。crash 后由 dispatcher 的 apps.event_outbox
    // scheduled job 续投（docs/APP_PLATFORM.md §27）。
    const host_event_bus = try app_platform.event_hub.acquireBus(&app);
    try app_platform.event_hub.attach(app_platform.service.AppsService, host_event_bus, &svc_state.apps_svc);
    svc_state.apps_svc.withEventBus(host_event_bus);

    // ── Background: task dispatcher + scheduled housekeeping ──
    var sched_state: wiring_scheduled.State = undefined;
    sched_state.init(.{
        .io = io,
        .tenant_id = svc_state.default_tenant_id,
        .user_store = &svc_state.store,
        .notify_store = &svc_state.notify_store,
        .audit_store = &svc_state.audit_store,
        .password_token_max_age = cfg.password_token_expiration_seconds,
        .verification_token_max_age = cfg.verification_token_expiration_seconds,
        .audit_retention_days = cfg.audit_retention_days,
        .apps_svc = &svc_state.apps_svc,
        .apps_supervisor = &svc_state.apps_supervisor,
    });
    var scheduled_runner = scheduled.ScheduledRunner{
        .jobs = &sched_state.jobs,
        // 多副本互斥:cron job 走 cron_locks 表锁（可续租约），未注入时单进程直跑。
        .lock_store = &svc_state.cron_lock_store,
    };

    var job_webhook_transport: @import("http/webhook_transport.zig").WebhookTransport = .init(io);
    const handler_registry = jobs.handlers(&svc_state.mailer, &job_webhook_transport);
    var dispatcher = task.service.Dispatcher.init(
        allocator,
        io,
        &svc_state.task_store,
        &handler_registry,
        cfg.task_retry_interval_seconds,
        300, // stale claim threshold (seconds)
    );
    dispatcher.scheduled = &scheduled_runner;
    dispatcher.worker_count = cfg.task_workers;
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
    // 限流器、API state、中间件链、路由挂载（顺序不变）都在 wiring_http.zig。
    var http_state: wiring_http.State = undefined;
    try http_state.init(&svc_state, .{
        .allocator = allocator,
        .io = io,
        .cfg = &cfg,
        .kind = kind,
        .module_count = module_count,
        .dispatcher = &dispatcher,
        .store_env = &store_env,
        .redis_ptr = redis_ptr,
    });
    defer http_state.deinit(allocator);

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
    const server_handle = try std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, ServerThread.run, .{&http_state.server});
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
                svc_state.cloud_svc.checkSiteLicense();
                last_license_check = now;
                std.log.info("[cloud] periodic license check: licensed={}", .{svc_state.cloud_svc.isLicensed()});
            }
        }
        // 每 5 分钟回收限流桶里的空闲键，让 `registry_max_keys` 上界只在真被刷 key
        // 时才起作用（正常流量下桶数远低于上界，不会被 LRU 淘汰掉活跃客户端）。
        const reap_now = zigmodu.time.wallClockSeconds(io);
        if (reap_now - last_rate_reap >= 300) {
            last_rate_reap = reap_now;
            mw_rate.reapIdle(&.{ &http_state.auth_registry, &http_state.shop_registry, &http_state.fan_registry, &http_state.apps_registry });
        }
        // 每分钟做一次池自维护：ping 空闲连接 + 按 max_idle_secs 回收久置的
        // （zent 池没有后台 reaper，BEST_PRACTICES §5f 要求调用方自己起定时器）。
        // 池是进程内的，每个实例各做各的——不走 cron 锁。
        if (reap_now - last_pool_maintain >= 60) {
            last_pool_maintain = reap_now;
            store_env.maintainPool();
        }
        // 追踪 span 攒批导出（不在请求路径上发网络请求）。
        if (http_state.tracing.enabled() and reap_now - last_trace_flush >= cfg.trace_flush_seconds) {
            last_trace_flush = reap_now;
            http_state.tracing.flush();
        }
    }
    std.log.info("shutdown signal received, draining in-flight requests...", .{});
    http_state.server.stop();
    server_handle.join();
    server_joined = true; // 已 join，defer 兜底不再重复 join
    std.log.info("server stopped gracefully", .{});
    // 在途请求已排空：把最后一批 span 推出去（defer http_state.deinit() 只释放不导出）。
    http_state.tracing.flush();

    // 订单支付总线是按进程生命周期堆分配的（见上面 `heap_bus` 的说明）。这里在
    // 在途请求已排空、模块停机尚未开始（`defer app.deinit()` 在 main 返回后才跑）
    // 的时刻释放并清空引用：此刻已无请求会发布事件，之后的任何路径看到的都是 null
    // 而不是悬垂指针，调试分配器也不会在每次停机时打泄漏报告。
    if (svc_state.shop_svc.order_paid_bus) |bus| {
        bus.deinit();
        allocator.destroy(bus);
        svc_state.shop_svc.order_paid_bus = null;
    }
    // 宿主事件 bus 的静态 listener 槽与 service 引用：在 registry 销毁前清掉。
    svc_state.apps_svc.event_bus = null;
    app_platform.event_hub.detach(app_platform.service.AppsService);
}
