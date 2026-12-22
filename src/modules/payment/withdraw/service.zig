//! withdraw 子域服务：提现申请 / 提现记录 + 微信支付 v2/v3 企业付款到零钱、商家转账
//! （方法正文逐字搬运自原 payment/service.zig）。宿主 PaymentService 在 composition root；
//! 提现持久层方法在 withdraw/persistence.zig。

const std = @import("std");
const zwechat = @import("zwechat");
const db_mod = @import("../../../db.zig");
const host = @import("../../../payment_service.zig");

const PaymentService = host.PaymentService;
const PaymentError = host.PaymentError;
const WithdrawListResult = host.WithdrawListResult;
const PayConfig = host.PayConfig;
const PayV2Config = host.PayV2Config;
const TransferV3Result = PaymentService.TransferV3Result;

/// Request a withdraw (pending). Balance is debited on approval (Phase 4).
pub fn requestWithdraw(self: *PaymentService, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64) PaymentError!i64 {
    if (amount <= 0) return error.InvalidAmount;
    const wallet_opt = self.store.getWallet(tenant_id, account_id, fan_id) catch |db_err| return db_mod.toServiceError(db_err);
    defer if (wallet_opt) |w| w.free(self.allocator);
    const wallet = wallet_opt orelse return error.WithdrawInsufficient;
    const balance_cents = std.fmt.parseInt(i64, wallet.balance, 10) catch |db_err| return db_mod.toServiceError(db_err);
    if (balance_cents < amount) return error.WithdrawInsufficient;
    return self.store.createWithdraw(tenant_id, account_id, fan_id, amount, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

/// 提现分页列表。HTTP 入口用 listWithdrawsBudget（带请求预算）。
pub fn listWithdraws(self: *PaymentService, page: usize, page_size: usize, tenant_id: i64, account_id: i64) PaymentError!WithdrawListResult {
    return self.listWithdrawsBudget(page, page_size, tenant_id, account_id, null);
}

/// listWithdraws 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）。
pub fn listWithdrawsBudget(self: *PaymentService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, budget_ms: ?i64) PaymentError!WithdrawListResult {
    return self.store.listWithdrawsBudget(page, page_size, tenant_id, account_id, budget_ms) catch |err| switch (err) {
        error.PoolWaitTimeout, error.QueryTimeout => error.RequestTimeout,
        else => error.Unexpected,
    };
}

/// v3 商家转账（**新版**：`POST /v3/fund-app/mch-transfer/transfer-bills`）。
///
/// 为什么不再自己拼报文：本仓库此前手写的是**老接口** `/v3/transfer/batches`
/// （"商家转账到零钱"），该接口对新商户已不再开放，等于这个管理端点指向了停用
/// 的 API；zwechat v0.4.5 提供 `pay/v3/transfer.zig` 走新版端点，这里改为直接
/// 调用它。
///
/// 新版语义要注意：HTTP 200 **只代表受理**，须看 `state`——`WAIT_USER_CONFIRM`
/// 时收款人要在微信里确认（`package_info` 供小程序拉起收款页），所以结果回给
/// 调用方而不是吞掉。`transfer_scene_id` 与场景报备信息是必填（微信按场景做风控），
/// 本仓库把 `remark` 作为"活动名称"报备内容，调用方可用 `scene_info_*` 覆盖。
pub fn transferV3(
    self: *PaymentService,
    allocator: std.mem.Allocator,
    cfg: PayConfig,
    openid: []const u8,
    amount: i64,
    out_bill_no: []const u8,
    transfer_scene_id: []const u8,
    scene_info_type: []const u8,
    scene_info_content: []const u8,
    remark: []const u8,
) PaymentError!TransferV3Result {
    if (cfg.mch_id.len == 0 or cfg.serial_no.len == 0 or cfg.private_key_pem.len == 0) return error.InvalidPayConfig;
    if (openid.len == 0 or out_bill_no.len == 0 or transfer_scene_id.len == 0 or amount <= 0) return error.InvalidPayArg;
    if (remark.len == 0) return error.InvalidPayArg;
    _ = self;

    var t = zwechat.pay.v3.TransferV3.init(.{
        .app_id = cfg.app_id,
        .mch_id = cfg.mch_id,
        .serial_no = cfg.serial_no,
        .private_key_pem = cfg.private_key_pem,
        .notify_url = cfg.notify_url,
    });
    var parsed = t.transfer(allocator, .{
        .out_bill_no = out_bill_no,
        .transfer_scene_id = transfer_scene_id,
        .openid = openid,
        .transfer_amount = amount,
        .transfer_remark = remark,
        .transfer_scene_report_infos = &.{.{ .info_type = scene_info_type, .info_content = scene_info_content }},
    }) catch |err| switch (err) {
        // 上游把"参数不合法"与"接口报错"分开：前者是我们的入参问题，别报成"转账失败"。
        error.InvalidArgument => return error.InvalidPayArg,
        error.ApiError => return error.PrepayFailed,
        else => return error.PrepayFailed,
    };
    defer parsed.deinit();
    const r = parsed.value;

    return .{
        .out_bill_no = try dupOrEmpty(allocator, r.out_bill_no),
        .transfer_bill_no = try dupOrEmpty(allocator, r.transfer_bill_no),
        .state = try dupOrEmpty(allocator, r.state),
        .package_info = try dupOrEmpty(allocator, r.package_info),
    };
}

/// 企业付款到零钱（V2 transfer，需证书双向认证）。复用 zwechat pay.transfer
/// （v0.4.x 起 TransferWalletResult 持有 _raw + deinit，UAF 已修）。
pub fn transferToWallet(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayV2Config, open_id: []const u8, amount: i64, desc: []const u8, partner_trade_no: []const u8) PaymentError!void {
    _ = self;
    var t = zwechat.pay.Transfer.init(.{
        .app_id = cfg.app_id,
        .mch_id = cfg.mch_id,
        .key = cfg.key,
        .notify_url = cfg.notify_url,
        .root_ca = cfg.root_ca,
    });
    var result = t.toWallet(allocator, .{
        .open_id = open_id,
        .amount = amount,
        .desc = desc,
        .partner_trade_no = partner_trade_no,
    }) catch return error.TransferFailed;
    defer result.deinit();
    if (!std.mem.eql(u8, result.return_code, "SUCCESS")) return error.TransferFailed;
}

fn dupOrEmpty(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return allocator.dupe(u8, s) catch error.PrepayFailed;
}
