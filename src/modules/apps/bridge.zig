//! App Bridge (G2) —— 宿主服务能力出口，给 App sidecar 调用。
//!
//! 路由 /api/v1/apps/{slug}/bridge/{capability} 是 `.auth = .public`（全局 JWT
//! 跳过），由本文件校验 sidecar → host 的 HMAC：
//!
//!   X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature
//!   signature = hex(HMAC-SHA256(app.secret, "{METHOD}\n{path}\n{ts}\n{tenant}"))
//!
//! 也接受宿主注入的安装 token（ZWEQ_APP_TOKEN，确定性、无过期）：
//!   Authorization: Bearer zqt.<tenant_id>.<slug>.<hex>
//!   hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))
//! 只有 `zqt.` 前缀的 Bearer 才当 token；其他 Authorization（如管理端 JWT）
//! 照旧走 HMAC 四头。token 认证成功后跳过四头 + 时间窗检查，manifest.bridge
//! 白名单 / 能力 / status 检查保持不变。
//!
//! path 是去掉 query 的请求路径（ctx.path，含 /api/v1 前缀），ts 是 Unix 秒并
//! 允许 ±300s 偏移。capability 必须被 manifest.bridge 声明，否则 403。
//!
//! v1 能力：audit.log（写审计）、setting.get（读站点配置；secret 类 key 不返回）。
//! v2 能力：user.get（按 id 取同租户用户的安全字段）、member.fan（按
//! account_id + openid 取粉丝安全字段）、task.enqueue（只允许入队调用方
//! App 自己命名空间 app.<slug>.* 的任务）。
//! v3 能力（只读）：payment.wallet / coupon.userlist / member_card.view /
//! distribution.get。全部走同一 HMAC + manifest.bridge 白名单，tenant 取
//! 签名头里的 X-Zweq-Tenant（不接受 query 的 tenant）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("manifest.zig");
const contract = @import("bridge_contract.zig");
const db_error = @import("../../middleware/db_error.zig");
const task_service_mod = @import("../task/service.zig");
const user_service_mod = @import("../user/service.zig");
const fan_store_mod = @import("../member/persistence.zig");

pub const MAX_SKEW_SECONDS: i64 = 300;
pub const MAX_TASK_PAYLOAD_BYTES: usize = 4096;
pub const MAX_TASK_DELAY_SECONDS: i64 = 7 * 24 * 3600;

// 进程级宿主服务注入（main.zig 装配时 set；bridge 保持无 api.zig 状态字段，
// 避免本就刚好 1800 行的 api.zig 再增长）。
var g_task_svc: ?*task_service_mod.TaskService = null;
var g_user_svc: ?*user_service_mod.UserService = null;
var g_fan_store: ?*fan_store_mod.FanStore = null;
/// member.fan.login 的 fan JWT 签发器（main.zig 注入，避免 bridge import user 模块）。
var g_fan_login_security: ?*zigmodu.security.AppSecurity = null;

pub fn setTaskService(svc: *task_service_mod.TaskService) void {
    g_task_svc = svc;
}

pub fn setUserService(svc: *user_service_mod.UserService) void {
    g_user_svc = svc;
}

pub fn setFanStore(store: *fan_store_mod.FanStore) void {
    g_fan_store = store;
}

/// member.fan.login 的 token 签发器（main.zig 的 `var sec`）。
pub fn setFanLoginIssuer(sec: *zigmodu.security.AppSecurity) void {
    g_fan_login_security = sec;
}

/// G2 v3 只读能力用的最小视图：不把 service 行原样透出（不含 tenant_id /
/// 其他租户数据 / secret 列）。这些 service 通过 main.zig 的 setter 注入，
/// 而不是在 apps 里 @import——coupon/member_card/distribution 都经 message →
/// module → apps 连回 apps，直接 import 会形成模块依赖环（validateModules
/// 在 app.start() 拒绝启动）。
pub const WalletView = struct {
    account_id: i64,
    fan_id: i64,
    balance: i64,
    updated_at: i64,
};

pub const CouponUserView = struct {
    id: i64,
    coupon_id: i64,
    code: []const u8,
    status: []const u8,
    used_at: i64,
    created_at: i64,
    title: []const u8,
    amount: i64,
    min_amount: i64,
    end_at: i64,
    expired: bool,
};

pub const CouponUserPage = struct {
    items: []const CouponUserView,
    total: i64,
};

pub const MemberCardView = struct {
    account_id: i64,
    openid: []const u8,
    level_name: []const u8,
    level: i64,
    discount: i64,
    points: i64,
    total_points: i64,
    created_at: i64,
};

pub const DistributorView = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    commission_balance: i64,
    total_commission: i64,
    status: i64,
    created_at: i64,
};

pub const WalletReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, tenant: i64, account_id: i64, fan_id: i64) anyerror!?WalletView,
};

pub const CouponUserReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8, page: usize, page_size: usize) anyerror!CouponUserPage,
};

pub const MemberCardReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8) anyerror!?MemberCardView,
};

pub const DistributorReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8) anyerror!?DistributorView,
};

var g_wallet_reader: ?WalletReader = null;
var g_coupon_user_reader: ?CouponUserReader = null;
var g_member_card_reader: ?MemberCardReader = null;
var g_distributor_reader: ?DistributorReader = null;

/// v3 适配：setter 是 anytype，避免 bridge.zig 直接 import 这些 service 模块
/// （见上）。适配函数只把 service 行裁成最小视图，字符串用请求 allocator
/// 复制（ctx.allocator 是连接 arena，随请求结束释放）。
pub fn setPaymentService(svc: anytype) void {
    const P = @TypeOf(svc.*);
    g_wallet_reader = .{ .ctx = @ptrCast(svc), .readFn = struct {
        fn read(ctx: *anyopaque, tenant: i64, account_id: i64, fan_id: i64) anyerror!?WalletView {
            const s: *P = @ptrCast(@alignCast(ctx));
            const row_opt = s.walletBalance(tenant, account_id, fan_id) catch |err| return err;
            const row = row_opt orelse return null;
            defer row.free(s.allocator);
            return .{
                .account_id = row.account_id,
                .fan_id = row.fan_id,
                .balance = std.fmt.parseInt(i64, row.balance, 10) catch 0,
                .updated_at = row.updated_at,
            };
        }
    }.read };
}

pub fn setCouponService(svc: anytype) void {
    const P = @TypeOf(svc.*);
    g_coupon_user_reader = .{
        .ctx = @ptrCast(svc),
        .readFn = struct {
            fn read(ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8, page: usize, page_size: usize) anyerror!CouponUserPage {
                const s: *P = @ptrCast(@alignCast(ctx));
                var result = s.listUserCoupons(page, page_size, tenant, account_id, openid, "", "") catch |err| return err;
                defer result.free(s.allocator);
                const items = try allocator.alloc(CouponUserView, result.items.len);
                // 视图里的字符串用请求 allocator 复制；ctx.allocator 是连接 arena，
                // 错误路径随请求结束释放（不做 errdefer 回收）。
                const now = zigmodu.time.wallClockSeconds(s.io);
                for (result.items, 0..) |row, i| {
                    var title: []const u8 = "";
                    var amount: i64 = 0;
                    var min_amount: i64 = 0;
                    var end_at: i64 = 0;
                    var expired = false;
                    if (s.getCouponById(tenant, row.coupon_id) catch |err| return err) |c| {
                        defer c.free(s.allocator);
                        title = try allocator.dupe(u8, c.title);
                        amount = std.fmt.parseInt(i64, c.amount, 10) catch 0;
                        min_amount = std.fmt.parseInt(i64, c.min_amount, 10) catch 0;
                        end_at = c.end_at;
                        expired = c.end_at > 0 and now > c.end_at;
                    }
                    items[i] = .{
                        .id = row.id,
                        .coupon_id = row.coupon_id,
                        .code = try allocator.dupe(u8, row.code),
                        .status = try allocator.dupe(u8, row.status),
                        .used_at = row.used_at,
                        .created_at = row.created_at,
                        .title = if (title.len == 0) try allocator.dupe(u8, "") else title,
                        .amount = amount,
                        .min_amount = min_amount,
                        .end_at = end_at,
                        .expired = expired,
                    };
                }
                return .{ .items = items, .total = result.total };
            }
        }.read,
    };
}

pub fn setMemberCardService(svc: anytype) void {
    const P = @TypeOf(svc.*);
    g_member_card_reader = .{ .ctx = @ptrCast(svc), .readFn = struct {
        fn read(ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8) anyerror!?MemberCardView {
            const s: *P = @ptrCast(@alignCast(ctx));
            const view_opt = s.view(tenant, account_id, openid) catch |err| return err;
            const v = view_opt orelse return null;
            defer v.free(s.allocator);
            return .{
                .account_id = account_id,
                .openid = try allocator.dupe(u8, v.openid),
                .level_name = try allocator.dupe(u8, v.level_name),
                .level = v.level,
                .discount = v.discount,
                .points = v.points,
                .total_points = v.total_points,
                .created_at = v.created_at,
            };
        }
    }.read };
}

pub fn setDistributionService(svc: anytype) void {
    const P = @TypeOf(svc.*);
    g_distributor_reader = .{ .ctx = @ptrCast(svc), .readFn = struct {
        fn read(ctx: *anyopaque, allocator: std.mem.Allocator, tenant: i64, account_id: i64, openid: []const u8) anyerror!?DistributorView {
            const s: *P = @ptrCast(@alignCast(ctx));
            const row_opt = s.getDistributor(tenant, account_id, openid) catch |err| return err;
            const row = row_opt orelse return null;
            defer row.free(s.allocator);
            return .{
                .id = row.id,
                .account_id = row.account_id,
                .openid = try allocator.dupe(u8, row.openid),
                .commission_balance = std.fmt.parseInt(i64, row.commission_balance, 10) catch 0,
                .total_commission = std.fmt.parseInt(i64, row.total_commission, 10) catch 0,
                .status = row.status,
                .created_at = row.created_at,
            };
        }
    }.read };
}

pub const PageQuery = struct { page: usize = 1, page_size: usize = 20 };
pub const MAX_BRIDGE_PAGE_SIZE: usize = 100;

/// coupon.userlist 的不透明游标：编码下一页页码（"p<page>"）。
/// 不带 cursor 时保持原 page/page_size 语义（created_at DESC）；带 cursor 时覆盖 page。
pub fn parseCouponCursor(text: []const u8) ?usize {
    if (text.len < 2 or text[0] != 'p') return null;
    const p = std.fmt.parseInt(usize, text[1..], 10) catch return null;
    if (p == 0) return null;
    return p;
}

pub fn encodeCouponCursor(allocator: std.mem.Allocator, page: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "p{d}", .{page});
}

/// 可选 page / page_size：缺省 1 / 20；非法（空串、非整数、0、超上限）→ null → 400。
pub fn parsePageQuery(page_text: ?[]const u8, page_size_text: ?[]const u8) ?PageQuery {
    var out: PageQuery = .{};
    if (page_text) |t| {
        if (t.len == 0) return null;
        const p = std.fmt.parseInt(usize, t, 10) catch return null;
        if (p == 0) return null;
        out.page = p;
    }
    if (page_size_text) |t| {
        if (t.len == 0) return null;
        const ps = std.fmt.parseInt(usize, t, 10) catch return null;
        if (ps == 0 or ps > MAX_BRIDGE_PAGE_SIZE) return null;
        out.page_size = ps;
    }
    return out;
}

/// account_id / fan_id：非负整数（0 合法，例如 C 端 account_id 缺省 0）。
pub fn parseNonNegativeId(text: []const u8) ?i64 {
    const v = std.fmt.parseInt(i64, text, 10) catch return null;
    if (v < 0) return null;
    return v;
}

/// 与 member.fan 同一约束：非空且 ≤128 字节。
pub fn isValidOpenid(openid: []const u8) bool {
    return openid.len > 0 and openid.len <= 128;
}

/// 规范签名原文：METHOD\npath\nts\ntenant（message 即此 4 段用 \n 连接）。
pub fn mac(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [32]u8 {
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
    h.update(method);
    h.update("\n");
    h.update(path);
    h.update("\n");
    h.update(ts);
    h.update("\n");
    h.update(tenant);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn signHex(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [64]u8 {
    return std.fmt.bytesToHex(mac(secret, method, path, ts, tenant), .lower);
}

/// 常量时间比较（先解 hex 再逐字节比较）；secret 为空一律失败。
pub fn verifySignature(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8, signature_hex: []const u8) bool {
    if (secret.len == 0 or signature_hex.len != 64) return false;
    var given: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, signature_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, mac(secret, method, path, ts, tenant), given);
}

/// 安装 token 前缀：`zqt.<tenant_id>.<slug>.<hex>`。
pub const INSTALL_TOKEN_PREFIX = "zqt.";

/// 安装 token 的签名原文：`zqt\n<tenant_id>\n<slug>`（tenant_id 十进制）。
pub fn installTokenMac(secret: []const u8, tenant_id: i64, slug: []const u8) [32]u8 {
    var tbuf: [24]u8 = undefined;
    const tenant_text = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch unreachable;
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
    h.update("zqt\n");
    h.update(tenant_text);
    h.update("\n");
    h.update(slug);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// 确定性、无过期：`zqt.<tenant_id>.<slug>.<hex>`，
/// hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))。
/// 改 secret / 卸载 App（删行）后旧 token 自然验不过。
pub fn buildInstallToken(allocator: std.mem.Allocator, secret: []const u8, tenant_id: i64, slug: []const u8) ![]u8 {
    var tbuf: [24]u8 = undefined;
    const tenant_text = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch return error.InvalidInstallToken;
    const hex = std.fmt.bytesToHex(installTokenMac(secret, tenant_id, slug), .lower);
    return std.fmt.allocPrint(allocator, "{s}{s}.{s}.{s}", .{ INSTALL_TOKEN_PREFIX, tenant_text, slug, &hex });
}

pub const InstallToken = struct {
    tenant_id: i64,
    slug: []const u8,
    mac_hex: []const u8,
};

/// 拆 `zqt.<tenant_id>.<slug>.<hex>`（hex 用 lastIndexOf 切，slug 含 '.' 也不歧义）。
/// tenant_id 只认规范十进制（"01" 不接受）；hex 必须 64 位十六进制。
pub fn parseInstallToken(token: []const u8) ?InstallToken {
    if (!std.mem.startsWith(u8, token, INSTALL_TOKEN_PREFIX)) return null;
    const rest = token[INSTALL_TOKEN_PREFIX.len..];
    const first_dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const tenant_text = rest[0..first_dot];
    if (tenant_text.len == 0 or tenant_text.len > 20) return null;
    const after_tenant = rest[first_dot + 1 ..];
    const last_dot = std.mem.lastIndexOfScalar(u8, after_tenant, '.') orelse return null;
    const slug = after_tenant[0..last_dot];
    const mac_hex = after_tenant[last_dot + 1 ..];
    if (slug.len == 0 or slug.len > 128 or mac_hex.len != 64) return null;
    for (mac_hex) |c| {
        if (!std.ascii.isHex(c)) return null;
    }
    const tenant_id = std.fmt.parseInt(i64, tenant_text, 10) catch return null;
    if (tenant_id < 0) return null;
    var tbuf: [24]u8 = undefined;
    const canon = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch return null;
    if (!std.mem.eql(u8, canon, tenant_text)) return null;
    return .{ .tenant_id = tenant_id, .slug = slug, .mac_hex = mac_hex };
}

/// 用 app.secret 重算并常量时间比较 hex；slug 必须等于请求路径里的 slug；secret 空一律失败。
pub fn verifyInstallToken(secret: []const u8, token: []const u8, slug: []const u8) bool {
    if (secret.len == 0) return false;
    const parsed = parseInstallToken(token) orelse return false;
    if (!std.mem.eql(u8, parsed.slug, slug)) return false;
    var given: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, parsed.mac_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, installTokenMac(secret, parsed.tenant_id, parsed.slug), given);
}

/// 从 Authorization 头里取安装 token：`Bearer zqt....`（scheme 大小写不敏感）。
/// 不是 zqt. 前缀的 Bearer 返回 null —— 那是别的凭据（如管理端 JWT），照旧走 HMAC 头。
pub fn bearerInstallToken(header: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, header, " \t");
    const scheme = "bearer ";
    if (trimmed.len <= scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..scheme.len], scheme)) return null;
    const token = std.mem.trim(u8, trimmed[scheme.len..], " \t");
    if (!std.mem.startsWith(u8, token, INSTALL_TOKEN_PREFIX)) return null;
    return token;
}

/// ts 必须是整数（秒），与 now 的差在 ±MAX_SKEW_SECONDS 内。
pub fn timestampFresh(now: i64, ts_text: []const u8) bool {
    if (ts_text.len == 0 or ts_text.len > 20) return false;
    const ts = std.fmt.parseInt(i64, ts_text, 10) catch return false;
    const diff = @as(i128, now) - @as(i128, ts);
    return diff >= -MAX_SKEW_SECONDS and diff <= MAX_SKEW_SECONDS;
}

pub fn hasCapability(bridge: []const []const u8, capability: []const u8) bool {
    for (bridge) |c| {
        if (std.mem.eql(u8, c, capability)) return true;
    }
    return false;
}

/// task.enqueue 只允许调用方 App 自己的命名空间：`app.<slug>.<action>`。
/// `apps.event.deliver` / `mail.send` 等宿主内部任务名一律拒绝，防止 App
/// 伪造内部任务或触发高权限 handler。action 仅允许字母数字和 . _ - :。
pub fn isAllowedTaskName(name: []const u8, slug: []const u8) bool {
    if (slug.len == 0 or name.len == 0 or name.len > 128) return false;
    if (!std.mem.startsWith(u8, name, "app.")) return false;
    const after_app = name[4..];
    if (!std.mem.startsWith(u8, after_app, slug)) return false;
    if (after_app.len <= slug.len + 1) return false;
    if (after_app[slug.len] != '.') return false;
    const action = after_app[slug.len + 1 ..];
    if (action.len == 0) return false;
    for (action) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-' and c != ':') return false;
    }
    return true;
}

/// 明显是 secret 的站点配置 key（按名字保守判定；bridge setting.get 一律拒绝）。
pub fn isSecretSettingKey(key: []const u8) bool {
    var buf: [128]u8 = undefined;
    const n = @min(key.len, buf.len);
    for (key[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const lower = buf[0..n];
    const needles = [_][]const u8{ "secret", "password", "passwd", "token", "private", "credential", "certificate", "cert" };
    for (needles) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return true;
    }
    var it = std.mem.tokenizeAny(u8, lower, "_-.");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "key")) return true;
    }
    return false;
}

const AuditLogReq = struct {
    action: []const u8 = "",
    detail: []const u8 = "",
};

const TaskEnqueueReq = struct {
    name: []const u8 = "",
    payload: []const u8 = "",
    delay_seconds: ?i64 = null,
};

const FanLoginReq = struct {
    account_id: i64,
    openid: []const u8,
};

pub const MAX_BATCH_CALLS: usize = 20;
pub const MAX_IDEMPOTENCY_KEY_BYTES: usize = 128;

/// bridge.batch 单条调用：capability 必填；query 是原始查询串（不含 '?'）；
/// body 只对 POST 能力有效（JSON 对象，原样转给子调用）。
const BatchCall = struct {
    capability: []const u8 = "",
    query: ?[]const u8 = null,
    body: ?std.json.Value = null,
};

const BatchReq = struct {
    calls: []const BatchCall = &.{},
};

const BatchResult = struct {
    capability: []const u8,
    status: u16,
    body: std.json.Value,
};

/// Idempotency-Key 头值：trim 后 1..128 字节；空/过长 → null（400）。
pub fn parseIdempotencyKey(raw: []const u8) ?[]const u8 {
    const k = std.mem.trim(u8, raw, " \t");
    if (k.len == 0 or k.len > MAX_IDEMPOTENCY_KEY_BYTES) return null;
    return k;
}

pub fn Bridge(comptime Self: type) type {
    return struct {
        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .POST, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
            .{ .method = .GET, .path = "apps/{slug}/bridge/{capability}", .handler = http.wrapHandler(Self, dispatch), .meta = .{ .auth = .public } },
            // 契约 discovery：{api_version, capabilities:[{name,version,method,idempotent,description}]}
            .{ .method = .GET, .path = "apps/{slug}/bridge", .handler = http.wrapHandler(Self, discovery), .meta = .{ .auth = .public } },
        };

        const CapabilityDto = struct {
            name: []const u8,
            version: u16,
            method: []const u8,
            idempotent: bool,
            description: []const u8,
        };

        /// GET /api/v1/apps/{slug}/bridge — 契约 discovery（public，无敏感信息）。
        fn discovery(ctx: *http.Context) !void {
            var list = std.ArrayList(CapabilityDto).empty;
            defer list.deinit(ctx.allocator);
            for (contract.all) |c| {
                try list.append(ctx.allocator, .{
                    .name = c.name,
                    .version = c.version,
                    .method = @tagName(c.method),
                    .idempotent = c.idempotent,
                    .description = c.description,
                });
            }
            try ctx.okValue(.{ .api_version = contract.api_version, .capabilities = list.items });
        }

        fn reject(ctx: *http.Context, status: u16, msg: []const u8) !void {
            try ctx.sendErrorResponse(status, status, msg);
        }

        fn dispatch(ctx: *http.Context) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = ctx.param("slug") orelse {
                try reject(ctx, 400, "缺少 slug");
                return;
            };
            const capability = ctx.param("capability") orelse {
                try reject(ctx, 400, "缺少 capability");
                return;
            };

            // 认证二选一：
            //   1) `Authorization: Bearer zqt....` —— 宿主注入的安装 token（见 buildInstallToken）。
            //      只认 `zqt.` 前缀：管理端 JWT 等别的 Bearer 不算安装 token，照旧回落 HMAC
            //      四头（闸门 code() 会给每个请求带 $AUTH，必须保持这一兼容）。
            //   2) X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature（原 HMAC 路径）。
            // 一旦被认作安装 token 就不再回退 HMAC：坏 token → 401。
            const install_token: ?[]const u8 = if (ctx.header("Authorization")) |auth| bearerInstallToken(auth) else null;

            var tenant_text: []const u8 = "";
            var ts_text: []const u8 = "";
            var signature: []const u8 = "";
            var tenant: i64 = 0;

            if (install_token) |tok| {
                const token_parsed = parseInstallToken(tok) orelse {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                };
                if (!std.mem.eql(u8, token_parsed.slug, slug)) {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                }
                tenant = token_parsed.tenant_id;
            } else {
                const hdr_slug = ctx.header("X-Zweq-App-Slug") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                tenant_text = ctx.header("X-Zweq-Tenant") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                ts_text = ctx.header("X-Zweq-Ts") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };
                signature = ctx.header("X-Zweq-Signature") orelse {
                    try reject(ctx, 401, "缺少 bridge 认证头");
                    return;
                };

                if (!std.mem.eql(u8, hdr_slug, slug)) {
                    try reject(ctx, 401, "bridge 认证失败");
                    return;
                }
                tenant = std.fmt.parseInt(i64, tenant_text, 10) catch {
                    try reject(ctx, 401, "bridge 认证失败");
                    return;
                };
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                if (!timestampFresh(now, ts_text)) {
                    try reject(ctx, 401, "bridge 时间戳超出允许窗口");
                    return;
                }
            }

            const app_opt = self.svc.get(tenant, slug) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            };
            defer app.free(self.svc.allocator);

            if (install_token) |tok| {
                if (!verifyInstallToken(app.secret, tok, slug)) {
                    try reject(ctx, 401, "bridge token 认证失败");
                    return;
                }
            } else if (!verifySignature(app.secret, ctx.method.toString(), ctx.path, ts_text, tenant_text, signature)) {
                try reject(ctx, 401, "bridge 认证失败");
                return;
            }
            if (!std.mem.eql(u8, app.status, "active")) {
                try reject(ctx, 403, "App 已停用");
                return;
            }

            var parsed = manifest_mod.parse(self.svc.allocator, app.manifest, slug) catch {
                try reject(ctx, 500, "App manifest 无效");
                return;
            };
            defer parsed.deinit();
            if (!hasCapability(parsed.value.bridge, capability)) {
                try reject(ctx, 403, "bridge 能力未在 manifest.bridge 声明");
                return;
            }

            // 契约（bridge_contract.all）是 capability 的唯一事实来源；
            // 这里的 switch 序号必须和 contract.all 的顺序一一对应。
            const cap_idx = contract.indexOf(capability) orelse {
                try reject(ctx, 403, "未知的 bridge 能力");
                return;
            };
            // 写型能力（contract.idempotent == false）的 Idempotency-Key：
            // 命中 (tenant, slug, capability, key) → 原样回放第一次成功响应的 data JSON。
            var idem_key: ?[]const u8 = null;
            if (!contract.all[cap_idx].idempotent) {
                if (ctx.header("Idempotency-Key")) |raw_key| {
                    const key = parseIdempotencyKey(raw_key) orelse {
                        try reject(ctx, 400, "Idempotency-Key 不合法");
                        return;
                    };
                    const hit = self.svc.store.getIdempotency(tenant, slug, capability, key) catch |err| {
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    if (hit) |row| {
                        defer row.free(self.svc.store.allocator);
                        ctx.setHeader("X-Idempotency-Replay", "1") catch {};
                        try ctx.ok(row.result_json);
                        return;
                    }
                    idem_key = key;
                }
            }
            switch (cap_idx) {
                0 => try auditLog(ctx, self, app.id, slug, tenant, idem_key),
                1 => try settingGet(ctx, self, &parsed.value, tenant),
                2 => try userGet(ctx, tenant),
                3 => try memberFan(ctx, tenant),
                4 => try taskEnqueue(ctx, self, tenant, slug, idem_key),
                5 => try paymentWallet(ctx, tenant),
                6 => try couponUserlist(ctx, tenant),
                7 => try memberCardView(ctx, tenant),
                8 => try distributionGet(ctx, tenant),
                9 => try bridgeBatch(ctx, self, slug, tenant, &parsed.value, app.secret),
                10 => try memberFanLogin(ctx, self, tenant, slug, idem_key),
                else => try reject(ctx, 403, "未知的 bridge 能力"),
            }
        }

        fn auditLog(ctx: *http.Context, self: *Self, app_id: i64, slug: []const u8, tenant: i64, idem_key: ?[]const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "audit.log 需要 POST");
                return;
            }
            const audit = self.audit orelse {
                try reject(ctx, 503, "audit 服务未启用");
                return;
            };
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(AuditLogReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const action = std.mem.trim(u8, parsed.value.action, " \t\r\n");
            if (action.len == 0 or action.len > 128) {
                try reject(ctx, 400, "action 不能为空且不超过 128 字节");
                return;
            }
            if (parsed.value.detail.len > 4096) {
                try reject(ctx, 400, "detail 不能超过 4096 字节");
                return;
            }
            const actor = std.fmt.allocPrint(ctx.allocator, "app:{s}", .{slug}) catch return error.OutOfMemory;
            audit.log(0, actor, action, "app", app_id, parsed.value.detail, http.RequestUtil.getRealIp(ctx), true, tenant);
            try finishWrite(ctx, self, tenant, slug, "audit.log", idem_key, .{ .logged = true, .action = action });
        }

        fn settingGet(ctx: *http.Context, self: *Self, m: *const manifest_mod.Manifest, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "setting.get 需要 GET");
                return;
            }
            const key = ctx.queryParam("key") orelse {
                try reject(ctx, 400, "缺少 key");
                return;
            };
            if (key.len == 0 or key.len > 128) {
                try reject(ctx, 400, "key 不合法");
                return;
            }
            if (isSecretSettingKey(key) or manifestSecretSetting(m.settings, key)) {
                try reject(ctx, 403, "secret 配置不可通过 bridge 读取");
                return;
            }
            const settings = self.settings orelse {
                try reject(ctx, 503, "setting 服务未启用");
                return;
            };
            const row_opt = settings.get(tenant, key) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "配置不存在");
                return;
            };
            defer row.free(settings.allocator);
            try ctx.okValue(.{ .key = key, .value = row.value });
        }

        fn manifestSecretSetting(settings: []const manifest_mod.Setting, key: []const u8) bool {
            for (settings) |s| {
                if (std.mem.eql(u8, s.key, key) and std.mem.eql(u8, s.type, "secret")) return true;
            }
            return false;
        }

        fn userGet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "user.get 需要 GET");
                return;
            }
            const id_text = ctx.queryParam("id") orelse {
                try reject(ctx, 400, "缺少 id");
                return;
            };
            const id = std.fmt.parseInt(i64, id_text, 10) catch {
                try reject(ctx, 400, "id 不合法");
                return;
            };
            if (id <= 0) {
                try reject(ctx, 400, "id 不合法");
                return;
            }
            const svc = g_user_svc orelse {
                try reject(ctx, 503, "user 服务未启用");
                return;
            };
            const row_opt = svc.getUserById(id) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "用户不存在");
                return;
            };
            defer row.free(svc.store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "用户不存在");
                return;
            }
            // 只返回最小安全字段；不含密码哈希 / token / 其他敏感列。
            try ctx.okValue(.{ .id = row.id, .name = row.name, .email = row.email, .admin = row.admin });
        }

        fn memberFan(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "member.fan 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_text, 10) catch {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (openid.len == 0 or openid.len > 128) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const store = g_fan_store orelse {
                try reject(ctx, 503, "member 服务未启用");
                return;
            };
            const row_opt = store.getByOpenid(tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "粉丝不存在");
                return;
            };
            defer row.free(store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "粉丝不存在");
                return;
            }
            try ctx.okValue(.{ .id = row.id, .openid = row.openid, .nickname = row.nickname, .subscribed = row.subscribed, .points = row.points });
        }

        fn taskEnqueue(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, idem_key: ?[]const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "task.enqueue 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(TaskEnqueueReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            if (!isAllowedTaskName(parsed.value.name, slug)) {
                try reject(ctx, 400, "task name 必须为 app.<slug>.<action>（仅字母数字及 . _ - :）");
                return;
            }
            if (parsed.value.payload.len > MAX_TASK_PAYLOAD_BYTES) {
                try reject(ctx, 400, "payload 不能超过 4096 字节");
                return;
            }
            const delay = parsed.value.delay_seconds orelse 0;
            if (delay < 0 or delay > MAX_TASK_DELAY_SECONDS) {
                try reject(ctx, 400, "delay_seconds 必须在 0..604800 之间");
                return;
            }
            const svc = g_task_svc orelse {
                try reject(ctx, 503, "task 服务未启用");
                return;
            };
            const now = zigmodu.time.wallClockSeconds(svc.io);
            const available_at: i64 = if (delay > 0) now + delay else 0;
            const id = svc.enqueue(parsed.value.name, parsed.value.payload, available_at, tenant) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            try finishWrite(ctx, self, tenant, slug, "task.enqueue", idem_key, .{ .id = id, .name = parsed.value.name, .delay_seconds = delay, .available_at = available_at });
        }

        /// 写能力成功响应的统一出口：带 Idempotency-Key → 先存 data JSON，再返回同一份 data。
        fn finishWrite(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, capability: []const u8, idem_key: ?[]const u8, value: anytype) !void {
            if (idem_key) |key| {
                const json = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{});
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                if (self.svc.store.putIdempotency(tenant, slug, capability, key, json, now)) |_| {} else |err| {
                    std.log.warn("[bridge] Idempotency-Key 存储失败 cap={s} err={s}", .{ capability, @errorName(err) });
                }
                try ctx.ok(json);
                return;
            }
            try ctx.okValue(value);
        }

        /// bridge.batch：按请求顺序调用同机 bridge 子能力（≤20 个）。
        /// 子调用走本机回环 HTTP（Host 头 + HMAC 四头）→ 同一个 dispatch 的
        /// 认证 / manifest 白名单 / 契约 switch 再走一遍，不复制 handler 逻辑。
        fn bridgeBatch(ctx: *http.Context, self: *Self, slug: []const u8, tenant: i64, m: *const manifest_mod.Manifest, secret: []const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "bridge.batch 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(BatchReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            if (parsed.value.calls.len > MAX_BATCH_CALLS) {
                try reject(ctx, 400, "calls 不能超过 20 个");
                return;
            }
            const host = ctx.header("host") orelse ctx.header(":authority") orelse ctx.header("authority") orelse {
                try reject(ctx, 400, "缺少 Host");
                return;
            };
            if (host.len == 0 or host.len > 256 or std.mem.indexOfScalar(u8, host, '/') != null) {
                try reject(ctx, 400, "Host 不合法");
                return;
            }

            var results = std.ArrayList(BatchResult).empty;
            defer results.deinit(ctx.allocator);
            for (parsed.value.calls) |call| {
                try results.append(ctx.allocator, try runBatchCall(self, ctx, slug, tenant, m, secret, host, call));
            }
            try ctx.okValue(.{ .results = results.items });
        }

        fn runBatchCall(self: *Self, ctx: *http.Context, slug: []const u8, tenant: i64, m: *const manifest_mod.Manifest, secret: []const u8, host: []const u8, call: BatchCall) !BatchResult {
            const capability = call.capability;
            if (capability.len == 0 or capability.len > 128) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "capability 不合法" } };
            }
            if (std.mem.eql(u8, capability, "bridge.batch")) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "bridge.batch 不能递归调用" } };
            }
            const cap_idx = contract.indexOf(capability) orelse {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "未知的 bridge 能力" } };
            };
            if (!hasCapability(m.bridge, capability)) {
                return .{ .capability = capability, .status = 403, .body = .{ .string = "bridge 能力未在 manifest.bridge 声明" } };
            }
            const cap = contract.all[cap_idx];
            const is_post = cap.method == .POST;
            if (!is_post and call.body != null) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "只有 POST 能力可以带 body" } };
            }
            if (call.body) |v| {
                if (v != .object) {
                    return .{ .capability = capability, .status = 400, .body = .{ .string = "body 必须是 JSON 对象" } };
                }
            }
            var query: []const u8 = call.query orelse "";
            if (query.len > 0 and query[0] == '?') query = query[1..];
            if (query.len > 4096) {
                return .{ .capability = capability, .status = 400, .body = .{ .string = "query 过长" } };
            }

            const path = try std.fmt.allocPrint(ctx.allocator, "/api/v1/apps/{s}/bridge/{s}", .{ slug, capability });
            const url = if (query.len > 0)
                try std.fmt.allocPrint(ctx.allocator, "http://{s}{s}?{s}", .{ host, path, query })
            else
                try std.fmt.allocPrint(ctx.allocator, "http://{s}{s}", .{ host, path });
            const ts = try std.fmt.allocPrint(ctx.allocator, "{d}", .{zigmodu.time.wallClockSeconds(self.svc.io)});
            const tenant_text = try std.fmt.allocPrint(ctx.allocator, "{d}", .{tenant});
            const sig = signHex(secret, cap.method.toString(), path, ts, tenant_text);

            var client = zigmodu.http.HttpClient.init(self.svc.allocator, self.svc.io, 4, 10_000);
            defer client.deinit();
            var req = zigmodu.http.HttpClient.HttpRequest.init(ctx.allocator, cap.method.toString(), url);
            defer req.deinit();
            req.setHeader("X-Zweq-App-Slug", slug) catch {};
            req.setHeader("X-Zweq-Tenant", tenant_text) catch {};
            req.setHeader("X-Zweq-Ts", ts) catch {};
            req.setHeader("X-Zweq-Signature", &sig) catch {};
            if (is_post) {
                if (call.body) |v| {
                    const body_json = try std.json.Stringify.valueAlloc(ctx.allocator, v, .{});
                    req.setHeader("Content-Type", "application/json") catch {};
                    req.setBody(body_json) catch {};
                }
            }
            var resp = client.request(req) catch |err| {
                std.log.warn("[bridge.batch] 子调用失败 slug={s} cap={s} err={s}", .{ slug, capability, @errorName(err) });
                return .{ .capability = capability, .status = 502, .body = .{ .string = "子调用请求失败" } };
            };
            defer resp.deinit();
            const value = std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, resp.body, .{}) catch (std.json.Value{ .string = resp.body });
            return .{ .capability = capability, .status = resp.status_code, .body = value };
        }

        fn paymentWallet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "payment.wallet 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const fan_text = ctx.queryParam("fan_id") orelse {
                try reject(ctx, 400, "缺少 fan_id");
                return;
            };
            const fan_id = parseNonNegativeId(fan_text) orelse {
                try reject(ctx, 400, "fan_id 不合法");
                return;
            };
            const reader = g_wallet_reader orelse {
                try reject(ctx, 503, "payment 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, tenant, account_id, fan_id) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (view_opt) |v| {
                try ctx.okValue(.{ .account_id = v.account_id, .fan_id = v.fan_id, .balance = v.balance, .updated_at = v.updated_at });
                return;
            }
            // 与 payment.wallet HTTP 接口一致：无钱包行 → 余额 0（不是 404）。
            try ctx.okValue(.{ .account_id = account_id, .fan_id = fan_id, .balance = @as(i64, 0), .updated_at = @as(i64, 0) });
        }

        fn couponUserlist(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "coupon.userlist 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            var page = parsePageQuery(ctx.queryParam("page"), ctx.queryParam("page_size")) orelse {
                try reject(ctx, 400, "page / page_size 不合法");
                return;
            };
            if (ctx.queryParam("cursor")) |cursor_text| {
                if (ctx.queryParam("page") != null) {
                    try reject(ctx, 400, "cursor 与 page 不能同时使用");
                    return;
                }
                page.page = parseCouponCursor(cursor_text) orelse {
                    try reject(ctx, 400, "cursor 不合法");
                    return;
                };
            }
            const reader = g_coupon_user_reader orelse {
                try reject(ctx, 503, "coupon 服务未启用");
                return;
            };
            const result = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid, page.page, page.page_size) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const total_u: usize = if (result.total > 0) @intCast(result.total) else 0;
            const has_more = page.page < (total_u + page.page_size - 1) / page.page_size;
            const next_cursor: ?[]const u8 = if (has_more) try encodeCouponCursor(ctx.allocator, page.page + 1) else null;
            try ctx.okValue(.{ .list = result.items, .total = result.total, .page = page.page, .page_size = page.page_size, .next_cursor = next_cursor });
        }

        fn memberCardView(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "member_card.view 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const reader = g_member_card_reader orelse {
                try reject(ctx, 503, "member_card 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const view = view_opt orelse {
                try reject(ctx, 404, "会员卡不存在");
                return;
            };
            try ctx.okValue(.{
                .account_id = view.account_id,
                .openid = view.openid,
                .level_name = view.level_name,
                .level = view.level,
                .discount = view.discount,
                .points = view.points,
                .total_points = view.total_points,
                .created_at = view.created_at,
            });
        }

        fn distributionGet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "distribution.get 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const reader = g_distributor_reader orelse {
                try reject(ctx, 503, "distribution 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const view = view_opt orelse {
                try reject(ctx, 404, "分销员不存在");
                return;
            };
            try ctx.okValue(.{
                .id = view.id,
                .account_id = view.account_id,
                .openid = view.openid,
                .commission_balance = view.commission_balance,
                .total_commission = view.total_commission,
                .status = view.status,
                .created_at = view.created_at,
            });
        }

        /// member.fan.login：旧 shop cLogin（content.zig）——fan get-or-create
        /// （nickname "小程序用户" / subscribed true，now = 宿主钟）后签 fan JWT
        /// （roles=["fan"]、tenant aud "0"）。返回 {token}。
        fn memberFanLogin(ctx: *http.Context, self: *Self, tenant: i64, slug: []const u8, idem_key: ?[]const u8) !void {
            if (ctx.method != .POST) {
                try reject(ctx, 405, "member.fan.login 需要 POST");
                return;
            }
            const body = ctx.body orelse {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            var parsed = std.json.parseFromSlice(FanLoginReq, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch {
                try reject(ctx, 400, "请求体格式错误");
                return;
            };
            defer parsed.deinit();
            const account_id = parsed.value.account_id;
            const openid = parsed.value.openid;
            if (account_id <= 0) {
                try reject(ctx, 400, "account_id 不合法");
                return;
            }
            if (openid.len == 0 or openid.len > 128) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const store = g_fan_store orelse {
                try reject(ctx, 503, "member 服务未启用");
                return;
            };
            const sec = g_fan_login_security orelse {
                try reject(ctx, 503, "token 签发服务未启用");
                return;
            };

            const fan_opt = store.getByOpenid(tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (fan_opt) |row| {
                row.free(store.allocator);
            } else {
                const now = zigmodu.time.wallClockSeconds(self.svc.io);
                _ = store.upsert(tenant, account_id, openid, "", "小程序用户", "", true, now, now) catch |err| {
                    try db_error.sendDbError(ctx, err);
                    return;
                };
            }
            const token = sec.module.generateTokenWithTenant(openid, &.{"fan"}, "0") catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer sec.module.allocator.free(token);
            try finishWrite(ctx, self, tenant, slug, "member.fan.login", idem_key, .{ .token = token });
        }
    };
}
