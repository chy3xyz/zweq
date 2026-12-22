//! payment 服务内核（composition root）—— `PaymentService` 宿主与共享类型。
//!
//! zmodu 0.43.21：子域（wallet / recharge / withdraw）不能 import 组合层，所以宿主
//! `PaymentService` 与共享类型放在 src/ 顶层（zmodu composition root）；方法按子域分在
//! <domain>/service.zig，此处按原名桥接。原 `payment/service.zig` 保留为 re-export 门面，
//! `payment.service.*` 对外引用面不变。

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const persist = @import("payment_persistence.zig");

pub const WalletRow = persist.WalletRow;
pub const RechargeOrderRow = persist.RechargeOrderRow;
pub const RechargeOrderListResult = persist.RechargeOrderListResult;
pub const WithdrawRow = persist.WithdrawRow;
pub const WithdrawListResult = persist.WithdrawListResult;

pub const PaymentError = error{
    InvalidAmount,
    InvalidOrderNo,
    OrderNotFound,
    WithdrawInsufficient,
    InvalidPayConfig,
    /// 转账入参不合法（新版商家转账要求商户单号、转账场景、金额为正、备注非空）。
    InvalidPayArg,
    PrepayFailed,
    RefundFailed,
    TransferFailed,
    /// 请求预算耗尽（zent PoolWaitTimeout/QueryTimeout，见 request_budget 闸门）。
    RequestTimeout,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

/// WeChat Pay v3 merchant configuration (read from site settings).
pub const PayConfig = struct {
    mch_id: []const u8 = "",
    app_id: []const u8 = "",
    serial_no: []const u8 = "",
    private_key_pem: []const u8 = "",
    notify_url: []const u8 = "",
    platform_cert: []const u8 = "",

    pub fn deinit(self: PayConfig, allocator: std.mem.Allocator) void {
        // 仅 free 实际 dupe 过的字段（readPayConfig 只 dupe 非空值；
        // 未配置字段保持 "" 字面量，free 会崩溃）。
        if (self.mch_id.len > 0) allocator.free(self.mch_id);
        if (self.app_id.len > 0) allocator.free(self.app_id);
        if (self.serial_no.len > 0) allocator.free(self.serial_no);
        if (self.private_key_pem.len > 0) allocator.free(self.private_key_pem);
        if (self.notify_url.len > 0) allocator.free(self.notify_url);
        if (self.platform_cert.len > 0) allocator.free(self.platform_cert);
    }
};

/// V2 商户配置（退款 / 企业付款等 mTLS 接口用，从站点设置读）。
pub const PayV2Config = struct {
    app_id: []const u8 = "",
    mch_id: []const u8 = "",
    key: []const u8 = "",
    notify_url: []const u8 = "",
    /// 商户证书 P12 文件路径（mTLS 双向认证；密码 = mch_id）。
    root_ca: []const u8 = "",

    pub fn deinit(self: PayV2Config, allocator: std.mem.Allocator) void {
        // 仅 free 实际 dupe 过的字段（readPayV2Config 只 dupe 非空值）。
        if (self.app_id.len > 0) allocator.free(self.app_id);
        if (self.mch_id.len > 0) allocator.free(self.mch_id);
        if (self.key.len > 0) allocator.free(self.key);
        if (self.notify_url.len > 0) allocator.free(self.notify_url);
        if (self.root_ca.len > 0) allocator.free(self.root_ca);
    }
};

/// A prepared JSAPI unified-order request (caller frees).
pub const PrepayRequest = struct {
    url: []const u8,
    body: []const u8,
    auth: []const u8,

    pub fn deinit(self: PrepayRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        allocator.free(self.body);
        allocator.free(self.auth);
    }
};

/// 小程序 `wx.requestPayment` 所需参数（caller frees）。
pub const JsapiPayParams = struct {
    time_stamp: []const u8,
    nonce_str: []const u8,
    package: []const u8,
    sign_type: []const u8,
    pay_sign: []const u8,

    pub fn deinit(self: JsapiPayParams, allocator: std.mem.Allocator) void {
        allocator.free(self.time_stamp);
        allocator.free(self.nonce_str);
        allocator.free(self.package);
        allocator.free(self.sign_type);
        allocator.free(self.pay_sign);
    }
};

const parts_wallet = @import("modules/payment/wallet/service.zig");
const parts_recharge = @import("modules/payment/recharge/service.zig");
const parts_withdraw = @import("modules/payment/withdraw/service.zig");

pub const PaymentService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.PaymentStore,
    /// v3 回调验签+解密一体化实例（NotifyVerifier），按配置惰性创建并驻留——
    /// 平台证书缓存跨回调复用，避免每次回调都打 /v3/certificates。
    v3_verifier: ?zwechat.pay.v3.notify.NotifyVerifier = null,
    /// NotifyVerifier 非线程安全（证书缓存 refresh 整体替换）→ 自旋锁串行化。
    /// 临界区含一次可能的证书拉取（网络），正确性优先于并发度：回调本身低频。
    v3_guard: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 非充值订单的支付回调钩子：processV3Plaintext 找不到充值订单时调用
    /// （例如 App 订阅订单 AppOrder）。返回 true = 已处理。
    extra_order_hook: ?ExtraOrderHook = null,

    pub const ExtraOrderHook = struct {
        ctx: *anyopaque,
        on_plaintext: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, plain: []const u8) bool,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.PaymentStore) PaymentService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    pub fn now(self: *PaymentService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    /// Generate a unique order number: `R<unix>_<8 hex>`.
    pub fn genOrderNo(self: *PaymentService, allocator: std.mem.Allocator) ![]const u8 {
        var rand_bytes: [4]u8 = undefined;
        {
            var file = try std.Io.Dir.cwd().openFile(self.io, "/dev/urandom", .{});
            errdefer file.close(self.io);
            const read = try file.readPositionalAll(self.io, &rand_bytes, 0);
            if (read != rand_bytes.len) return error.Unexpected;
        }
        return std.fmt.allocPrint(allocator, "R{d}_{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
            self.now(),
            rand_bytes[0],
            rand_bytes[1],
            rand_bytes[2],
            rand_bytes[3],
        });
    }

    /// v3 商家转账的应答（caller 用 `deinit` 释放）。
    pub const TransferV3Result = struct {
        out_bill_no: []u8,
        transfer_bill_no: []u8,
        /// `ACCEPTED` / `PROCESSING` / `WAIT_USER_CONFIRM` / `TRANSFERING` /
        /// `SUCCESS` / `FAIL` / `CANCELING` / `CANCELLED`
        state: []u8,
        /// 仅 `WAIT_USER_CONFIRM` 返回：小程序拉起收款页所需。
        package_info: []u8,

        pub fn deinit(self: TransferV3Result, allocator: std.mem.Allocator) void {
            allocator.free(self.out_bill_no);
            allocator.free(self.transfer_bill_no);
            allocator.free(self.state);
            allocator.free(self.package_info);
        }
    };

    // ── 方法按子域分文件（正文见 wallet|recharge|withdraw/service.zig），此处按原名桥接 ──

    // wallet
    pub const payWithBalance = parts_wallet.payWithBalance;
    pub const walletBalance = parts_wallet.walletBalance;

    // recharge（含微信支付 v2/v3 网关）
    pub const createRechargeOrder = parts_recharge.createRechargeOrder;
    pub const completeRecharge = parts_recharge.completeRecharge;
    pub const completeRechargeBudget = parts_recharge.completeRechargeBudget;
    pub const listOrders = parts_recharge.listOrders;
    pub const listOrdersBudget = parts_recharge.listOrdersBudget;
    pub const buildPrepayRequest = parts_recharge.buildPrepayRequest;
    pub const fetchJsapiPayParams = parts_recharge.fetchJsapiPayParams;
    pub const createV3RechargeOrder = parts_recharge.createV3RechargeOrder;
    pub const buildRefundV3Request = parts_recharge.buildRefundV3Request;
    pub const refundV3 = parts_recharge.refundV3;
    pub const refundV2 = parts_recharge.refundV2;
    pub const verifyV3NotifySignature = parts_recharge.verifyV3NotifySignature;
    pub const handleV3Notify = parts_recharge.handleV3Notify;
    pub const processV3Plaintext = parts_recharge.processV3Plaintext;
    pub const verifyAndDecryptV3Notify = parts_recharge.verifyAndDecryptV3Notify;
    pub const ensureV3VerifierLocked = parts_recharge.ensureV3VerifierLocked;
    pub const deinitV3Verifier = parts_recharge.deinitV3Verifier;

    // withdraw
    pub const requestWithdraw = parts_withdraw.requestWithdraw;
    pub const listWithdraws = parts_withdraw.listWithdraws;
    pub const listWithdrawsBudget = parts_withdraw.listWithdrawsBudget;
    pub const transferV3 = parts_withdraw.transferV3;
    pub const transferToWallet = parts_withdraw.transferToWallet;
};
