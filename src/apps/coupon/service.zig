//! Coupon service — 优惠券模板/领券/核销业务 + message 模块 Receiver 接入。
//!
//! 完整电商营销场景：券模板（面额/门槛/总量/每人限领/有效期）→ 用户领券
//! （库存 + 限领 + 有效期校验，生成券码）→ 核销（unused→used 幂等）。
//! 公众号消息「领券」经 Receiver 领取第一个可领的券。

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");
const message_mod = @import("../../apps_core.zig").message.service;
const module_mod = @import("../../apps_core.zig").module.service;
const db_mod = @import("../../apps_core.zig").db;

pub const CouponRow = persist.CouponRow;
pub const CouponListResult = persist.CouponListResult;
pub const CouponUserRow = persist.CouponUserRow;
pub const CouponUserListResult = persist.CouponUserListResult;

pub const CouponError = error{
    InvalidInput,
    NotFound,
    OutOfStock,
    LimitReached,
    NotStarted,
    Expired,
    AlreadyUsed,
    /// 请求预算耗尽（zent PoolWaitTimeout/QueryTimeout，见 request_budget 闸门）。
    RequestTimeout,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

pub const CouponService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.CouponStore,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.CouponStore) CouponService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    fn now(self: *CouponService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    pub fn createCoupon(self: *CouponService, tenant_id: i64, account_id: i64, title: []const u8, amount: i64, min_amount: i64, total: i64, per_user: i64, start_at: i64, end_at: i64, status: i64) CouponError!i64 {
        if (std.mem.trim(u8, title, " \t").len == 0) return error.InvalidInput;
        if (amount < 0 or min_amount < 0 or total < 0) return error.InvalidInput;
        if (per_user < 1) return error.InvalidInput;
        return self.store.createCoupon(tenant_id, account_id, title, amount, min_amount, total, @max(1, per_user), start_at, end_at, status, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// `status` 为 -1 表示不过滤；0 下架 / 1 上架（C 端固定传 1）。
    pub fn listCoupons(self: *CouponService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, status: i64) CouponError!CouponListResult {
        return self.listCouponsBudget(page, page_size, tenant_id, account_id, keyword, status, null);
    }

    /// listCoupons 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
    /// 查询超预算 → zent QueryTimeout/PoolWaitTimeout → RequestTimeout。
    pub fn listCouponsBudget(self: *CouponService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, status: i64, budget_ms: ?i64) CouponError!CouponListResult {
        return self.store.listCouponsBudget(page, page_size, tenant_id, account_id, keyword, status, budget_ms) catch |err| switch (err) {
            error.PoolWaitTimeout, error.QueryTimeout => error.RequestTimeout,
            else => error.Unexpected,
        };
    }

    /// 上下架：1 上架 / 0 下架。
    pub fn setCouponStatus(self: *CouponService, id: i64, status: i64) CouponError!bool {
        return self.store.setCouponStatus(id, status, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn getCoupon(self: *CouponService, id: i64) CouponError!?CouponRow {
        return self.store.getCoupon(id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn deleteCoupon(self: *CouponService, id: i64) CouponError!void {
        self.store.deleteCoupon(id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 按 id 取单条（tenant 过滤）——管理端详情读取（C 端领券仍走
    /// 无 tenant 过滤的 `getCoupon`，券先经本租户列表校验）。
    pub fn getCouponById(self: *CouponService, tenant_id: i64, id: i64) CouponError!?CouponRow {
        return self.store.getById(tenant_id, id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 整体更新券模板（account 作用域不变：account_id 不参与更新）。
    /// `title` 空 → InvalidInput；券不存在或不属于本 tenant → NotFound；
    /// store 影响 0 行也视为成功（幂等）。校验规则跟随 `createCoupon`。
    pub fn updateCoupon(self: *CouponService, tenant_id: i64, id: i64, title: []const u8, amount: i64, min_amount: i64, total: i64, per_user: i64, start_at: i64, end_at: i64, status: i64) CouponError!void {
        if (std.mem.trim(u8, title, " \t").len == 0) return error.InvalidInput;
        if (amount < 0 or min_amount < 0 or total < 0) return error.InvalidInput;
        if (per_user < 1) return error.InvalidInput;
        const row_opt = self.store.getById(tenant_id, id) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.update` 的同名捕获触发启发式
        const row = row_opt orelse return error.NotFound;
        defer row.free(self.allocator);
        _ = self.store.update(id, title, amount, min_amount, total, @max(1, per_user), start_at, end_at, status, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 领券：事务化 count-issued + count-per-user + insert，杜绝并发越过 total 上限。
    /// `code` 由 service 在事务外生成（urandom，与 DB 无关），事务失败时 errdefer 释放。
    pub fn claimCoupon(self: *CouponService, allocator: std.mem.Allocator, tenant_id: i64, account_id: i64, openid: []const u8, coupon_id: i64) CouponError![]u8 {
        const now_secs = self.now();
        const code = self.genCode(allocator) catch |db_err| return db_mod.toServiceError(db_err);
        errdefer allocator.free(code);
        self.store.claimAtomic(tenant_id, account_id, openid, coupon_id, code, now_secs) catch |err| return err;
        return code;
    }

    /// 核销：unused→used（幂等）。已 used 返回 AlreadyUsed。
    pub fn useCoupon(self: *CouponService, code: []const u8) CouponError!void {
        const u_opt = self.store.getByCode(code) catch |db_err| return db_mod.toServiceError(db_err);
        const u = u_opt orelse return error.NotFound;
        defer u.free(self.allocator);
        if (std.mem.eql(u8, u.status, "used")) return error.AlreadyUsed;
        if (std.mem.eql(u8, u.status, "expired")) return error.Expired;
        self.store.setStatus(u.id, "used", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 下单核销窄出口（shop createOrder 专用）：校验券码归属/未用/门槛后标记
    /// used，返回减免金额。全部读写走调用方事务的 `client`——核销标记必须与
    /// 订单同事务提交/回滚（订单回滚时券不得被扣），故无法走本 service 的
    /// 非事务方法；语义与原先 shop 内联直读 CouponStore 完全一致。
    pub fn redeemOnOrder(self: *CouponService, client: anytype, code: []const u8, openid: []const u8, total: i64) CouponError!i64 {
        const u_opt = self.store.getByCodeOn(client, code) catch |db_err| return db_mod.toServiceError(db_err);
        const u = u_opt orelse return error.InvalidInput;
        defer u.free(self.allocator);
        if (!std.mem.eql(u8, u.openid, openid)) return error.InvalidInput;
        if (!std.mem.eql(u8, u.status, "unused")) return error.InvalidInput;
        const c_opt = self.store.getCouponOn(client, u.coupon_id) catch |db_err| return db_mod.toServiceError(db_err);
        const c = c_opt orelse return error.InvalidInput;
        defer c.free(self.allocator);
        const coupon_min = std.fmt.parseInt(i64, c.min_amount, 10) catch |db_err| return db_mod.toServiceError(db_err);
        const coupon_amount = std.fmt.parseInt(i64, c.amount, 10) catch |db_err| return db_mod.toServiceError(db_err);
        if (coupon_min > 0 and total < coupon_min) return error.InvalidInput;
        self.store.setStatusOn(client, u.id, "used", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        return @min(coupon_amount, total);
    }

    pub fn listUserCoupons(self: *CouponService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: ?[]const u8, keyword: []const u8, status: []const u8) CouponError!CouponUserListResult {
        return self.store.listUserCoupons(page, page_size, tenant_id, account_id, openid, keyword, status) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 生成券码 `CP-XXXXXXXX`（8 字节 hex）。
    fn genCode(self: *CouponService, allocator: std.mem.Allocator) ![]u8 {
        var buf: [8]u8 = undefined;
        var file = try std.Io.Dir.cwd().openFile(self.io, "/dev/urandom", .{});
        defer file.close(self.io);
        const read = try file.readPositionalAll(self.io, &buf, 0);
        if (read != buf.len) return error.Unexpected;
        return std.fmt.allocPrint(allocator, "CP-{x:0>16}", .{std.mem.readInt(u64, &buf, .little)});
    }
};

/// Receiver context — 模块注册表（判断账号已绑定）+ 优惠券服务。
pub const ReceiverCtx = struct {
    module_svc: *module_mod.ModuleService,
    coupon_svc: *CouponService,
    io: std.Io,
};

/// `Receiver.handle`：识别「领券」，领取该账号第一个可领的券并回复券码。
pub fn receiverHandle(ctx: ?*anyopaque, allocator: std.mem.Allocator, msg: message_mod.IncomingMessage) anyerror!?message_mod.Reply {
    const c: *ReceiverCtx = @ptrCast(@alignCast(ctx orelse return null)); // audit: ignore b21 — ctx 是 wiring_services.State.coupon_ctx 的地址（main 帧常驻，注册时被回调引擎保留），非共享 map
    if (!std.mem.eql(u8, msg.msg_type, "text")) return null;
    if (!std.mem.eql(u8, msg.content, "领券")) return null;

    // 取该账号下第一个可领的券（仅上架，按创建倒序）。
    var coupons = c.coupon_svc.listCoupons(1, 10, msg.tenant_id, msg.account_id, "", 1) catch return null;
    defer coupons.free(allocator);
    if (coupons.items.len == 0) return null;

    var claimed: ?[]u8 = null;
    for (coupons.items) |cp| {
        claimed = c.coupon_svc.claimCoupon(allocator, msg.tenant_id, msg.account_id, msg.openid, cp.id) catch |err| switch (err) {
            error.OutOfStock, error.LimitReached, error.Expired, error.NotStarted => continue,
            else => null,
        };
        if (claimed != null) break;
    }
    const code = claimed orelse {
        return try message_mod.Reply.text(allocator, "优惠券已领完或暂未开放");
    };
    defer allocator.free(code);

    const text = try std.fmt.allocPrint(allocator, "🎫 领券成功！券码：{s}（核销时出示）", .{code});
    defer allocator.free(text);
    return try message_mod.Reply.text(allocator, text);
}
