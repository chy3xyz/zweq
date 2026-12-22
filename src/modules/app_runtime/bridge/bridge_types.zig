//! App Bridge 共享类型 / 常量 / 校验辅助 / 宿主服务注入（自 bridge.zig 拆出）。
//!
//! - v3 只读能力的最小视图 + reader 函数表 + 进程级 setter（anytype，绕开
//!   apps → coupon/member_card/distribution 的模块依赖环）
//! - 分页 / cursor / id / openid 的纯校验辅助
//! - 各能力组共用的常量（task.enqueue 限额、Idempotency-Key）

const std = @import("std");
const zigmodu = @import("zmodu");
const task_service_mod = @import("../../task/service.zig");
const user_service_mod = @import("../../user/service.zig");
const fan_store_mod = @import("../../member/service.zig");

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

pub const MAX_IDEMPOTENCY_KEY_BYTES: usize = 128;

/// Idempotency-Key 头值：trim 后 1..128 字节；空/过长 → null（400）。
pub fn parseIdempotencyKey(raw: []const u8) ?[]const u8 {
    const k = std.mem.trim(u8, raw, " \t");
    if (k.len == 0 or k.len > MAX_IDEMPOTENCY_KEY_BYTES) return null;
    return k;
}

// ── 进程级宿主服务读取器 ──────────────────────────────────────────
// 拆分前 handler 直接读同文件的全局 var；拆到 comptime Mixin 文件后经这些
// 访问器取同一份状态（setter 仍写原全局，语义不变）。
pub fn taskService() ?*task_service_mod.TaskService {
    return g_task_svc;
}

pub fn userService() ?*user_service_mod.UserService {
    return g_user_svc;
}

pub fn fanStore() ?*fan_store_mod.FanStore {
    return g_fan_store;
}

pub fn fanLoginIssuer() ?*zigmodu.security.AppSecurity {
    return g_fan_login_security;
}

pub fn walletReader() ?WalletReader {
    return g_wallet_reader;
}

pub fn couponUserReader() ?CouponUserReader {
    return g_coupon_user_reader;
}

pub fn memberCardReader() ?MemberCardReader {
    return g_member_card_reader;
}

pub fn distributorReader() ?DistributorReader {
    return g_distributor_reader;
}
