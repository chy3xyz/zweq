//! Runtime configuration for zweq — read from environment variables.
//! Env var prefix: ZWEQ_.

const std = @import("std");

pub const Config = struct {
    http_port: u16 = 8000,
    /// 并发连接上限（HTTP_MAX_CONNECTIONS；0 = 不限）。超限连接立即回 503，
    /// 防 accept 洪泛耗尽 fd/内存。默认 1024 是宽裕值。
    http_max_connections: usize = 1024,
    /// 单请求总预算毫秒（ZWEQ_REQUEST_TIMEOUT_MS，框架 request_timeout_ms）。
    /// connFiber 每个请求据此武装 ctx.deadline_ms；0 = 不武装（无界）。
    /// 该预算经 db.zig 的桥 opt-in 传入 zent 事务/查询入口。
    http_request_timeout_ms: u32 = 30_000,
    /// 请求预算闸门（ZWEQ_REQUEST_BUDGET_ENABLED，默认开）。关掉后
    /// budgetGate 中间件直通：不再预算耗尽即 408，也不再在下游错误且
    /// 预算耗尽时把 500 改判成 408（zent 入口仍携带 deadline，属无副作用）。
    request_budget_enabled: bool = true,
    /// 请求级 DB lease（ZWEQ_DB_LEASE，默认开）：整请求复用一条池连接（zent 0.99.5
    /// pool.lease()）。关掉 → 每语句借还（旧行为：池竞争多，但请求不会长期占住连接）。
    db_lease_enabled: bool = true,
    /// 部署环境（ZWEQ_ENV）。设为 "production" 时即使 sqlite 也启用生产
    /// fail-closed（JWT/CORS 强制显式配置 + 密钥强度检查）。
    zweq_env: []const u8 = "development",
    /// "sqlite" | "postgres" — which driver to open for the data store.
    db_driver: []const u8 = "sqlite",
    sqlite_path: []const u8 = "zweq.db",
    pg_conninfo: []const u8 = "host=localhost port=5432 dbname=zweq user=postgres password=postgres sslmode=prefer connect_timeout=10",
    /// HMAC key for JWT signing.
    jwt_secret: []const u8 = "dev-secret-change-me",
    /// True when ZWEQ_JWT_SECRET was explicitly set (fail-closed in prod).
    jwt_secret_explicit: bool = false,
    /// 轮换窗口内的旧 JWT 密钥（ZWEQ_JWT_SECRET_PREVIOUS），逗号分隔，
    /// 只验不签。轮换操作：旧密钥挪到这里，新密钥写入 ZWEQ_JWT_SECRET。
    jwt_secret_previous: []const u8 = "",
    /// Comma-separated IP allow-list for /metrics (empty = all; use in prod).
    metrics_allow_ips: []const u8 = "",
    /// Audit log retention in days (scheduled prune).
    audit_retention_days: i64 = 180,
    /// JWT lifetime in seconds.
    token_expiry_seconds: i64 = 24 * 3600,
    /// Password reset token lifetime in seconds.
    password_token_expiration_seconds: i64 = 3600,
    /// Public base URL used to build absolute links (e.g. reset links).
    /// Points at the SPA (dev server) by default so reset links open the
    /// frontend page, which then calls the API.
    app_host: []const u8 = "http://localhost:3001",
    /// Comma-separated CORS allow-list. "*" allows any origin (dev only);
    /// set e.g. `ZWEQ_CORS_ORIGINS=https://admin.example.com` in prod.
    cors_origins: []const u8 = "*",
    /// True when ZWEQ_CORS_ORIGINS was explicitly set (fail-closed in prod).
    cors_origins_explicit: bool = false,
    /// Mail transport. Empty host => console/log sink (dev). When set, SMTP
    /// is used (with STARTTLS when `smtp_starttls` is true).
    smtp_host: []const u8 = "",
    smtp_port: u16 = 587,
    smtp_username: []const u8 = "",
    smtp_password: []const u8 = "",
    smtp_from: []const u8 = "zweq@localhost",
    smtp_starttls: bool = true,
    /// Also log every outbound email at info level (useful in dev).
    mail_console: bool = true,
    /// Email verification token lifetime in seconds.
    verification_token_expiration_seconds: i64 = 24 * 3600,
    /// Upload directory (created on startup). Files are served from /files.
    upload_dir: []const u8 = "uploads",
    /// Frontend build output served by the single binary. Empty disables.
    static_dir: []const u8 = "web/dist",
    upload_max_bytes: usize = 10 * 1024 * 1024,
    /// In-memory cache capacity / TTL.
    cache_max_entries: usize = 1024,
    cache_ttl_seconds: u64 = 300,
    /// Background task dispatcher.
    task_workers: usize = 2,
    task_max_attempts: i64 = 3,
    task_retry_interval_seconds: i64 = 60,
    /// Master key used to encrypt AI provider API keys at rest
    /// (ZWEQ_AI_KEY_SECRET). Providers cannot be saved without it.
    ai_key_secret: []const u8 = "",
    /// Max agent runs per user per rolling 24h.
    ai_daily_run_limit: i64 = 100,
    /// 远端 zweq-cloud 服务 base url（如 `http://cloud:8100/api/v1`）。
    /// 空 = 本地模式（授权码/市场走本地 DB）。
    cloud_remote_url: []const u8 = "",
    /// 微信 API 基础 URL（ZWEQ_WECHAT_API_BASE，默认官方 `https://api.weixin.qq.com`）。
    /// 仅用于本机/测试环境把微信外呼指到 mock 服务器（e.g. http://127.0.0.1:9999）。
    wechat_api_base: []const u8 = "https://api.weixin.qq.com",
    /// 商城订单支付超时（秒），超时自动取消并回滚库存。
    shop_order_timeout: i64 = 1800,
    /// Redis 开关。启用后限流器切换到分布式固定窗口（多实例共享）。
    /// zmodu 0.43.17 起客户端支持 `requirepass` / ACL 用户名 / 非零 DB（#25）。
    redis_enable: bool = false,
    /// Redis 主机（redis_enable=true 时生效）。注意客户端按**字面 IP** 拨号，
    /// 不做 DNS——这里写 `localhost` 会 `InvalidCharacter`，用 `127.0.0.1`
    /// 或解析后的 IP。
    redis_host: []const u8 = "localhost",
    /// Redis 端口。
    redis_port: u16 = 6379,
    /// ACL 用户名（Redis 6+）；空 = 只发单参 `AUTH <password>`。
    redis_username: []const u8 = "",
    /// `requirepass` / ACL 口令；空 = 不认证。
    redis_password: []const u8 = "",
    /// 逻辑 DB；非 0 时每条新连接 `AUTH` 后跟 `SELECT`。
    redis_db: u32 = 0,
    /// OTLP 追踪端点（ZWEQ_OTLP_ENDPOINT）。空 = 关闭请求级追踪（不建 span、
    /// 不导出，零开销）；形如 `http://collector:4318/v1/traces`。
    otlp_endpoint: []const u8 = "",
    /// OTLP resource 的 service.name（ZWEQ_OTLP_SERVICE_NAME）。
    otlp_service_name: []const u8 = "zweq",
    /// span 攒批导出间隔秒（ZWEQ_TRACE_FLUSH_SECONDS）。导出在主循环做，
    /// 不在请求路径上发网络请求。
    trace_flush_seconds: i64 = 10,
    /// App sidecar base_url 是否允许字面内网/回环地址（本机 sidecar 需要 true）。
    /// 默认 false：apps:write 可能被租户管理员持有，不允许指向内网服务（SSRF 基线）。
    apps_allow_private_base_url: bool = false,
    /// App 包安装根目录（ZWEQ_APPS_INSTALL_DIR，默认 data/apps）。
    apps_install_dir: []const u8 = "data/apps",
    /// App 私有 SQLite 数据目录（ZWEQ_APPS_DATA_DIR，默认 <install_dir>/.data）。
    apps_data_dir: []const u8 = "",
    /// App sidecar 健康探针间隔毫秒（ZWEQ_APPS_HEALTH_INTERVAL_MS，默认 15000）。
    apps_health_interval_ms: u32 = 15_000,
    /// OTLP resource 的 service.version（ZWEQ_OTLP_SERVICE_VERSION）；空 = 省略。
    otlp_service_version: []const u8 = "",
    /// OTLP resource 的 deployment.environment（ZWEQ_OTLP_DEPLOYMENT_ENV）；
    /// 空 = 省略（不自动取 `ZWEQ_ENV`，避免开发环境的 instance 污染生产面板）。
    otlp_deployment_env: []const u8 = "",
    /// collector 鉴权头（ZWEQ_OTLP_HEADERS），`k=v,k2=v2`。空 = 只发 Content-Type。
    otlp_headers: []const u8 = "",
    /// 根 span 采样率（ZWEQ_OTLP_SAMPLE_RATIO，0..1，默认 1.0）。子 span 继承
    /// 入站 `traceparent` flags，不重复掷。
    otlp_sample_ratio: f64 = 1.0,

    pub fn fromEnv(environ: *const std.process.Environ.Map) Config {
        var cfg: Config = .{};
        cfg.http_port = parsePort(environ.get("ZWEQ_HTTP_PORT") orelse "8000");
        cfg.http_max_connections = parseIntUsize(environ.get("HTTP_MAX_CONNECTIONS") orelse "1024", 1024);
        cfg.http_request_timeout_ms = @intCast(parseInt64(environ.get("ZWEQ_REQUEST_TIMEOUT_MS") orelse "30000", 30000));
        cfg.request_budget_enabled = parseBool(environ.get("ZWEQ_REQUEST_BUDGET_ENABLED") orelse "true", true);
        cfg.zweq_env = environ.get("ZWEQ_ENV") orelse "development";
        cfg.db_driver = environ.get("ZWEQ_DB_DRIVER") orelse "sqlite";
        cfg.sqlite_path = environ.get("ZWEQ_SQLITE_PATH") orelse "zweq.db";
        cfg.pg_conninfo = environ.get("ZWEQ_PG_CONNINFO") orelse cfg.pg_conninfo;
        cfg.jwt_secret = environ.get("ZWEQ_JWT_SECRET") orelse "dev-secret-change-me";
        cfg.jwt_secret_explicit = environ.get("ZWEQ_JWT_SECRET") != null;
        cfg.jwt_secret_previous = environ.get("ZWEQ_JWT_SECRET_PREVIOUS") orelse "";
        cfg.metrics_allow_ips = environ.get("ZWEQ_METRICS_ALLOW_IPS") orelse "";
        cfg.shop_order_timeout = std.fmt.parseInt(i64, environ.get("ZWEQ_SHOP_ORDER_TIMEOUT") orelse "1800", 10) catch 1800;
        cfg.audit_retention_days = parseInt64(environ.get("ZWEQ_AUDIT_RETENTION_DAYS") orelse "180", 180);
        cfg.token_expiry_seconds = parseInt64(environ.get("ZWEQ_TOKEN_EXPIRY") orelse "86400", 86400);
        cfg.password_token_expiration_seconds = parseInt64(environ.get("ZWEQ_PASSWORD_TOKEN_EXPIRATION") orelse "3600", 3600);
        cfg.app_host = environ.get("ZWEQ_APP_HOST") orelse "http://localhost:3001";
        cfg.cors_origins = environ.get("ZWEQ_CORS_ORIGINS") orelse "*";
        cfg.cors_origins_explicit = environ.get("ZWEQ_CORS_ORIGINS") != null;
        cfg.smtp_host = environ.get("ZWEQ_SMTP_HOST") orelse "";
        cfg.smtp_port = parsePort(environ.get("ZWEQ_SMTP_PORT") orelse "587");
        cfg.smtp_username = environ.get("ZWEQ_SMTP_USERNAME") orelse "";
        cfg.smtp_password = environ.get("ZWEQ_SMTP_PASSWORD") orelse "";
        cfg.smtp_from = environ.get("ZWEQ_SMTP_FROM") orelse "zweq@localhost";
        cfg.smtp_starttls = parseBool(environ.get("ZWEQ_SMTP_STARTTLS") orelse "true", true);
        cfg.mail_console = parseBool(environ.get("ZWEQ_MAIL_CONSOLE") orelse "true", true);
        cfg.verification_token_expiration_seconds = parseInt64(environ.get("ZWEQ_VERIFICATION_TOKEN_EXPIRATION") orelse "86400", 86400);
        cfg.upload_dir = environ.get("ZWEQ_UPLOAD_DIR") orelse "uploads";
        cfg.static_dir = environ.get("ZWEQ_STATIC_DIR") orelse "web/dist";
        cfg.upload_max_bytes = parseIntUsize(environ.get("ZWEQ_UPLOAD_MAX_BYTES") orelse "10485760", 10 * 1024 * 1024);
        cfg.cache_max_entries = parseIntUsize(environ.get("ZWEQ_CACHE_MAX_ENTRIES") orelse "1024", 1024);
        cfg.cache_ttl_seconds = @intCast(parseInt64(environ.get("ZWEQ_CACHE_TTL_SECONDS") orelse "300", 300));
        cfg.task_workers = parseIntUsize(environ.get("ZWEQ_TASK_WORKERS") orelse "2", 2);
        cfg.task_max_attempts = parseInt64(environ.get("ZWEQ_TASK_MAX_ATTEMPTS") orelse "3", 3);
        cfg.task_retry_interval_seconds = parseInt64(environ.get("ZWEQ_TASK_RETRY_INTERVAL_SECONDS") orelse "60", 60);
        cfg.ai_key_secret = environ.get("ZWEQ_AI_KEY_SECRET") orelse "";
        cfg.ai_daily_run_limit = parseInt64(environ.get("ZWEQ_AI_DAILY_RUN_LIMIT") orelse "100", 100);
        cfg.cloud_remote_url = environ.get("ZWEQ_CLOUD_REMOTE_URL") orelse "";
        cfg.wechat_api_base = environ.get("ZWEQ_WECHAT_API_BASE") orelse "https://api.weixin.qq.com";
        cfg.redis_enable = parseBool(environ.get("ZWEQ_REDIS_ENABLE") orelse "false", false);
        cfg.redis_host = environ.get("ZWEQ_REDIS_HOST") orelse "localhost";
        cfg.redis_port = parsePort(environ.get("ZWEQ_REDIS_PORT") orelse "6379");
        cfg.redis_username = environ.get("ZWEQ_REDIS_USERNAME") orelse "";
        cfg.redis_password = environ.get("ZWEQ_REDIS_PASSWORD") orelse "";
        cfg.redis_db = parseU32(environ.get("ZWEQ_REDIS_DB") orelse "0", 0);
        cfg.otlp_endpoint = environ.get("ZWEQ_OTLP_ENDPOINT") orelse "";
        cfg.otlp_service_name = environ.get("ZWEQ_OTLP_SERVICE_NAME") orelse "zweq";
        cfg.trace_flush_seconds = parseInt64(environ.get("ZWEQ_TRACE_FLUSH_SECONDS") orelse "10", 10);
        cfg.apps_allow_private_base_url = parseBool(environ.get("ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL") orelse "false", false);
        cfg.apps_install_dir = environ.get("ZWEQ_APPS_INSTALL_DIR") orelse "data/apps";
        cfg.apps_data_dir = environ.get("ZWEQ_APPS_DATA_DIR") orelse "";
        cfg.apps_health_interval_ms = @intCast(std.math.clamp(parseInt64(environ.get("ZWEQ_APPS_HEALTH_INTERVAL_MS") orelse "15000", 15_000), 200, 3_600_000));
        cfg.otlp_service_version = environ.get("ZWEQ_OTLP_SERVICE_VERSION") orelse "";
        cfg.otlp_deployment_env = environ.get("ZWEQ_OTLP_DEPLOYMENT_ENV") orelse "";
        cfg.otlp_headers = environ.get("ZWEQ_OTLP_HEADERS") orelse "";
        cfg.otlp_sample_ratio = parseRatio(environ.get("ZWEQ_OTLP_SAMPLE_RATIO") orelse "1", 1.0);
        return cfg;
    }
};

fn parsePort(s: []const u8) u16 {
    return std.fmt.parseInt(u16, s, 10) catch 8000;
}

fn parseInt64(s: []const u8, default: i64) i64 {
    return std.fmt.parseInt(i64, s, 10) catch default;
}

fn parseIntUsize(s: []const u8, default: usize) usize {
    return std.fmt.parseInt(usize, s, 10) catch default;
}

fn parseU32(s: []const u8, default: u32) u32 {
    return std.fmt.parseInt(u32, s, 10) catch default;
}

/// 采样率：0..1，越界/NaN/非数字一律回落到默认值——宁可全采样也不要
/// 悄悄把整条链路采成空。
fn parseRatio(s: []const u8, default: f64) f64 {
    const v = std.fmt.parseFloat(f64, s) catch return default;
    if (std.math.isNan(v)) return default;
    return std.math.clamp(v, 0.0, 1.0);
}

fn parseBool(s: []const u8, default: bool) bool {
    if (std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "yes")) return true;
    if (std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "no")) return false;
    return default;
}
