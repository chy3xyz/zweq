//! recharge 子域服务：充值订单 + 微信支付 v2/v3 下单 / 回调 / 退款
//! （方法正文逐字搬运自原 payment/service.zig）。宿主 PaymentService 在 composition root。

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const zent = @import("zent");
const persist = @import("../../../payment_persistence.zig");
const db_mod = @import("../../../db.zig");
const host = @import("../../../payment_service.zig");

const PaymentService = host.PaymentService;
const PaymentError = host.PaymentError;
const PayConfig = host.PayConfig;
const PayV2Config = host.PayV2Config;
const PrepayRequest = host.PrepayRequest;
const JsapiPayParams = host.JsapiPayParams;
const RechargeOrderRow = host.RechargeOrderRow;
const RechargeOrderListResult = host.RechargeOrderListResult;

const JSAPI_ORDER_URL = "https://api.mch.weixin.qq.com/v3/pay/transactions/jsapi";
const JSAPI_ORDER_PATH = "/v3/pay/transactions/jsapi";
const REFUND_URL = "https://api.mch.weixin.qq.com/v3/refund/domestic/refunds";
const REFUND_PATH = "/v3/refund/domestic/refunds";

/// Create a recharge order (status pending). `fan_id` 0 = anonymous order.
pub fn createRechargeOrder(self: *PaymentService, allocator: std.mem.Allocator, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64) PaymentError!RechargeOrderRow {
    if (amount <= 0) return error.InvalidAmount;
    const order_no = self.genOrderNo(allocator) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：下一行 `_ = … db_err …` 的 `_ =` 是丢弃返回值，err 已用
    errdefer allocator.free(order_no);
    _ = self.store.createOrder(tenant_id, account_id, order_no, fan_id, amount, "mock", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    // Return the fresh order (re-read so the row has all fields).
    const row_opt = self.store.getOrderByNo(tenant_id, order_no) catch |db_err| return db_mod.toServiceError(db_err);
    const row = row_opt orelse return error.OrderNotFound;
    allocator.free(order_no);
    return row;
}

/// Complete a recharge: flip pending → paid and credit the wallet, both
/// in one transaction — a failure between the two writes rolls back so the
/// user never loses money. Idempotent: a second notify for the same order
/// (affected == 0, not pending) does nothing.
/// HTTP 入口用 completeRechargeBudget（带请求预算）。
pub fn completeRecharge(self: *PaymentService, tenant_id: i64, order_no: []const u8) PaymentError!bool {
    return self.completeRechargeBudget(tenant_id, order_no, null);
}

/// completeRecharge 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
/// 事务获取按剩余预算阻塞、超预算/已耗尽 → RequestTimeout。
pub fn completeRechargeBudget(self: *PaymentService, tenant_id: i64, order_no: []const u8, budget_ms: ?i64) PaymentError!bool {
    if (db_mod.budgetSpent(budget_ms)) return error.RequestTimeout;
    var exec_ctx = db_mod.execContext(budget_ms);
    var tx = zent.codegen.beginTxFromDriverCtx(persist.infos, self.store.client.driver, self.allocator, if (exec_ctx.deadline_ns != null) &exec_ctx else null) catch |err| switch (err) { // audit: ignore b11 — 误报：下方 `_ = … db_err …` 含子串 err 被 b11 当成了捕获名 err 的使用
        error.PoolWaitTimeout, error.QueryTimeout => return error.RequestTimeout,
        else => return error.Unexpected,
    };
    defer tx.deinit();

    const paid = self.store.markOrderPaidOn(tx.client, tenant_id, order_no, self.now()) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：下方 `_ = … db_err …` 的 `_ =` 是丢弃返回值，err 已用
    // affected == 0：订单不存在或已是 paid/closed，视为重复回调，幂等成功。
    if (!paid) return false;
    const row_opt = self.store.getOrderByNoOn(tx.client, tenant_id, order_no) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：下方 `_ = … db_err …` 的 `_ =` 是丢弃返回值，err 已用
    const row = row_opt orelse return error.OrderNotFound;
    defer row.free(self.allocator);
    const amount_cents = std.fmt.parseInt(i64, row.amount, 10) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：下一行 `_ = … db_err …` 的 `_ =` 是丢弃返回值，err 已用
    if (amount_cents > 0) {
        _ = self.store.creditWalletOn(tx.client, tenant_id, row.account_id, row.fan_id, amount_cents, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }
    tx.commit() catch |db_err| return db_mod.toServiceError(db_err);
    return true;
}

/// 充值订单分页列表。HTTP 入口用 listOrdersBudget（带请求预算）。
pub fn listOrders(self: *PaymentService, page: usize, page_size: usize, tenant_id: i64, account_id: i64) PaymentError!RechargeOrderListResult {
    return self.listOrdersBudget(page, page_size, tenant_id, account_id, null);
}

/// listOrders 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
/// 查询超预算 → zent QueryTimeout/PoolWaitTimeout → RequestTimeout。
pub fn listOrdersBudget(self: *PaymentService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, budget_ms: ?i64) PaymentError!RechargeOrderListResult {
    return self.store.listOrdersBudget(page, page_size, tenant_id, account_id, budget_ms) catch |err| switch (err) {
        error.PoolWaitTimeout, error.QueryTimeout => error.RequestTimeout,
        else => error.Unexpected,
    };
}

/// Build a WeChat Pay v3 JSAPI unified-order request (body + auth header).
/// Testable without network. Caller frees via `PrepayRequest.deinit`.
pub fn buildPrepayRequest(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayConfig, order_no: []const u8, amount: i64, description: []const u8, openid: []const u8) !PrepayRequest {
    _ = self;
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"appid\":\"{s}\",\"mchid\":\"{s}\",\"description\":\"{s}\",\"out_trade_no\":\"{s}\",\"notify_url\":\"{s}\",\"amount\":{{\"total\":{d},\"currency\":\"CNY\"}},\"payer\":{{\"openid\":\"{s}\"}}}}",
        .{ cfg.app_id, cfg.mch_id, description, order_no, cfg.notify_url, amount, openid },
    );
    errdefer allocator.free(body);

    const v3cfg = zwechat.pay.v3.Config{
        .app_id = cfg.app_id,
        .mch_id = cfg.mch_id,
        .serial_no = cfg.serial_no,
        .private_key_pem = cfg.private_key_pem,
        .notify_url = cfg.notify_url,
    };
    var sig = try zwechat.pay.v3.signer.buildAuthorizationHeader(allocator, v3cfg, "POST", JSAPI_ORDER_PATH, body);
    defer sig.deinit(allocator);
    const auth = try allocator.dupe(u8, sig.authorization);
    errdefer allocator.free(auth);
    const url = try allocator.dupe(u8, JSAPI_ORDER_URL);
    errdefer allocator.free(url);
    return .{ .url = url, .body = body, .auth = auth };
}

/// 调微信统一下单并生成小程序支付参数（需网络）。
pub fn fetchJsapiPayParams(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayConfig, order_no: []const u8, amount: i64, description: []const u8, openid: []const u8) PaymentError!JsapiPayParams {
    if (cfg.mch_id.len == 0 or cfg.app_id.len == 0 or cfg.serial_no.len == 0 or cfg.private_key_pem.len == 0) return error.InvalidPayConfig;

    var req_data = self.buildPrepayRequest(allocator, cfg, order_no, amount, description, openid) catch return error.PrepayFailed;
    defer req_data.deinit(allocator);

    var client = zigmodu.http.HttpClient.init(allocator, self.io, 4, 10_000);
    defer client.deinit();
    var req = zigmodu.http.HttpClient.HttpRequest.init(allocator, "POST", req_data.url);
    defer req.deinit();
    req.setHeader("Authorization", req_data.auth) catch return error.PrepayFailed;
    req.setHeader("Content-Type", "application/json") catch return error.PrepayFailed;
    req.setBody(req_data.body) catch return error.PrepayFailed;
    var resp = client.request(req) catch return error.PrepayFailed;
    defer resp.deinit();
    if (!resp.isSuccess()) return error.PrepayFailed;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return error.PrepayFailed;
    defer parsed.deinit();
    const prepay_id = objString(parsed.value, "prepay_id") orelse return error.PrepayFailed;

    const time_stamp = std.fmt.allocPrint(allocator, "{d}", .{self.now()}) catch return error.PrepayFailed;
    errdefer allocator.free(time_stamp);
    const nonce_str = genNonce(allocator, self.io) catch return error.PrepayFailed;
    errdefer allocator.free(nonce_str);
    const package = std.fmt.allocPrint(allocator, "prepay_id={s}", .{prepay_id}) catch return error.PrepayFailed;
    errdefer allocator.free(package);

    const message = std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}\n{s}\n", .{ cfg.app_id, time_stamp, nonce_str, package }) catch return error.PrepayFailed;
    defer allocator.free(message);
    const pay_sign = zwechat.util.rsa.rsaSign(allocator, message, cfg.private_key_pem) catch return error.PrepayFailed;
    const sign_type = allocator.dupe(u8, "RSA") catch return error.PrepayFailed;
    errdefer allocator.free(sign_type);

    return .{
        .time_stamp = time_stamp,
        .nonce_str = nonce_str,
        .package = package,
        .sign_type = sign_type,
        .pay_sign = pay_sign,
    };
}

/// Create a recharge order via real WeChat Pay v3 JSAPI prepay.
/// Requires merchant config; returns error.PrepayFailed on API failure.
pub fn createV3RechargeOrder(self: *PaymentService, allocator: std.mem.Allocator, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64, openid: []const u8, cfg: PayConfig) PaymentError!RechargeOrderRow {
    if (amount <= 0) return error.InvalidAmount;
    if (cfg.mch_id.len == 0 or cfg.app_id.len == 0 or cfg.serial_no.len == 0 or cfg.private_key_pem.len == 0) return error.InvalidPayConfig;

    const order_no = self.genOrderNo(allocator) catch |db_err| return db_mod.toServiceError(db_err);
    errdefer allocator.free(order_no);

    var req_data = self.buildPrepayRequest(allocator, cfg, order_no, amount, "zweq recharge", openid) catch return error.PrepayFailed;
    defer req_data.deinit(allocator);

    var client = zigmodu.http.HttpClient.init(allocator, self.io, 4, 10_000);
    defer client.deinit();
    var req = zigmodu.http.HttpClient.HttpRequest.init(allocator, "POST", req_data.url);
    defer req.deinit();
    req.setHeader("Authorization", req_data.auth) catch return error.PrepayFailed;
    req.setHeader("Content-Type", "application/json") catch return error.PrepayFailed;
    req.setBody(req_data.body) catch return error.PrepayFailed;
    var resp = client.request(req) catch return error.PrepayFailed;
    defer resp.deinit();
    if (!resp.isSuccess()) return error.PrepayFailed;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return error.PrepayFailed;
    defer parsed.deinit();
    _ = objString(parsed.value, "prepay_id") orelse return error.PrepayFailed;

    _ = self.store.createOrder(tenant_id, account_id, order_no, fan_id, amount, "wxpay_v3", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    const row_opt = self.store.getOrderByNo(tenant_id, order_no) catch |db_err| return db_mod.toServiceError(db_err);
    const row = row_opt orelse return error.OrderNotFound;
    allocator.free(order_no);
    return row;
}

/// 构造 v3 退款请求（url/body/auth，无网络）。可单测。
pub fn buildRefundV3Request(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayConfig, out_trade_no: []const u8, out_refund_no: []const u8, refund_amount: i64, total_amount: i64) PaymentError!PrepayRequest {
    _ = self;
    const body = std.fmt.allocPrint(
        allocator,
        "{{\"out_trade_no\":\"{s}\",\"out_refund_no\":\"{s}\",\"amount\":{{\"refund\":{d},\"total\":{d},\"currency\":\"CNY\"}}}}",
        .{ out_trade_no, out_refund_no, refund_amount, total_amount },
    ) catch return error.PrepayFailed;
    errdefer allocator.free(body);
    const v3cfg = zwechat.pay.v3.Config{
        .app_id = cfg.app_id,
        .mch_id = cfg.mch_id,
        .serial_no = cfg.serial_no,
        .private_key_pem = cfg.private_key_pem,
        .notify_url = cfg.notify_url,
    };
    var sig = zwechat.pay.v3.signer.buildAuthorizationHeader(allocator, v3cfg, "POST", REFUND_PATH, body) catch return error.PrepayFailed;
    defer sig.deinit(allocator);
    const auth = allocator.dupe(u8, sig.authorization) catch return error.PrepayFailed;
    errdefer allocator.free(auth);
    const url = allocator.dupe(u8, REFUND_URL) catch return error.PrepayFailed;
    return .{ .url = url, .body = body, .auth = auth };
}

/// v3 退款（refund/domestic/refunds）。需商户证书配置。
pub fn refundV3(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayConfig, out_trade_no: []const u8, out_refund_no: []const u8, refund_amount: i64, total_amount: i64) PaymentError!void {
    if (cfg.mch_id.len == 0 or cfg.serial_no.len == 0 or cfg.private_key_pem.len == 0) return error.InvalidPayConfig;
    var req_data = self.buildRefundV3Request(allocator, cfg, out_trade_no, out_refund_no, refund_amount, total_amount) catch return error.PrepayFailed;
    defer req_data.deinit(allocator);

    var client = zigmodu.http.HttpClient.init(allocator, self.io, 4, 10_000);
    defer client.deinit();
    var req = zigmodu.http.HttpClient.HttpRequest.init(allocator, "POST", req_data.url);
    defer req.deinit();
    req.setHeader("Authorization", req_data.auth) catch return error.PrepayFailed;
    req.setHeader("Content-Type", "application/json") catch return error.PrepayFailed;
    req.setBody(req_data.body) catch return error.PrepayFailed;
    var resp = client.request(req) catch return error.PrepayFailed;
    defer resp.deinit();
    if (!resp.isSuccess()) return error.PrepayFailed;
}

/// V2 退款（secapi/pay/refund，需证书双向认证）。复用 zwechat pay.refund
/// （v0.4.x 起 RefundResult 持有 _raw + deinit，UAF 已修）。
pub fn refundV2(self: *PaymentService, allocator: std.mem.Allocator, cfg: PayV2Config, out_trade_no: []const u8, out_refund_no: []const u8, total_fee: []const u8, refund_fee: []const u8, refund_desc: []const u8) PaymentError!void {
    _ = self;
    var r = zwechat.pay.Refund.init(.{
        .app_id = cfg.app_id,
        .mch_id = cfg.mch_id,
        .key = cfg.key,
        .notify_url = cfg.notify_url,
        .root_ca = cfg.root_ca,
    });
    var result = r.refund(allocator, .{
        .out_trade_no = out_trade_no,
        .out_refund_no = out_refund_no,
        .total_fee = total_fee,
        .refund_fee = refund_fee,
        .notify_url = cfg.notify_url,
        .refund_desc = refund_desc,
    }) catch return error.RefundFailed;
    defer result.deinit();
    if (!std.mem.eql(u8, result.return_code, "SUCCESS") or !std.mem.eql(u8, result.result_code, "SUCCESS")) return error.RefundFailed;
}

/// Verify a WeChat Pay v3 notify signature (RSA-SHA256, platform public
/// key). Content = "{timestamp}\n{nonce}\n{body}\n".
pub fn verifyV3NotifySignature(self: *PaymentService, allocator: std.mem.Allocator, platform_cert_pem: []const u8, timestamp: []const u8, nonce: []const u8, signature_b64: []const u8, body: []const u8) !bool {
    _ = self;
    const content = try std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}\n", .{ timestamp, nonce, body });
    defer allocator.free(content);
    return zwechat.util.rsa.rsaVerify(allocator, content, signature_b64, platform_cert_pem) catch false;
}

/// Handle a WeChat Pay v3 notify: decrypt the AES-256-GCM resource, extract
/// out_trade_no + trade_state, and complete the recharge (idempotent).
/// Returns true when an order was processed, false when the notify is
/// malformed/irrelevant.
///
/// 注意：本入口只解密不验签——解密只证明发送方持有 APIv3 密钥，不构成
/// 来源认证。生产回调请走 `verifyAndDecryptV3Notify`（验签+解密一体化）；
/// 本入口保留给「仅配置 APIv3 密钥、无商户证书材料」的最小部署与既有测试。
pub fn handleV3Notify(self: *PaymentService, allocator: std.mem.Allocator, api_v3_key: []const u8, body: []const u8) !bool {
    if (api_v3_key.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return false;
    defer parsed.deinit();
    const resource = parsed.value.object.get("resource") orelse return false;
    const ciphertext = objString(resource, "ciphertext") orelse return false;
    const aad = objString(resource, "associated_data") orelse "";
    const nonce = objString(resource, "nonce") orelse return false;

    const plain = zwechat.pay.v3.decryptNotifyResource(allocator, api_v3_key, ciphertext, aad, nonce) catch return false;
    defer allocator.free(plain);
    return self.processV3Plaintext(allocator, plain);
}

/// 解密后的业务明文 → 幂等入账。`verifyAndDecryptV3Notify` 与
/// `handleV3Notify` 共用的后半段（trade_state / out_trade_no → complete）。
pub fn processV3Plaintext(self: *PaymentService, allocator: std.mem.Allocator, plain: []const u8) !bool {
    var inner = std.json.parseFromSlice(std.json.Value, allocator, plain, .{}) catch return false;
    defer inner.deinit();
    const trade_state = objString(inner.value, "trade_state") orelse return false;
    const out_trade_no = objString(inner.value, "out_trade_no") orelse return false;
    if (!std.mem.eql(u8, trade_state, "SUCCESS")) return false;

    // Resolve tenant from the order (notify carries no tenant id).
    const row_opt = self.store.getOrderByNoAny(out_trade_no) catch return false;
    if (row_opt) |row| {
        defer row.free(self.allocator);
        return self.completeRecharge(row.tenant_id, out_trade_no) catch false;
    }
    // 不是充值订单 → 交给注册的其它订单处理器（App 订阅订单等）。
    if (self.extra_order_hook) |h| {
        return h.on_plaintext(h.ctx, allocator, plain);
    }
    return false;
}

/// 验签 + 解密一体化（zwechat `NotifyVerifier`，推荐回调入口）。
/// 平台证书按 Wechatpay-Serial 自动拉取 /v3/certificates（缓存 + 轮换重拉）；
/// 时间戳窗口防重放（±300s）；`PUB_KEY_ID_` 前缀走公钥模式。
/// 任一环节失败即 error（**fail-closed**，调用方应回 4xx/5xx 让微信重发）。
/// 返回 owned 明文（调用方 free）。
pub fn verifyAndDecryptV3Notify(
    self: *PaymentService,
    allocator: std.mem.Allocator,
    cfg: zwechat.pay.v3.Config,
    headers: zwechat.pay.v3.notify.NotifyHeaders,
    body: []const u8,
) ![]u8 {
    while (self.v3_guard.swap(true, .acquire)) {}
    defer self.v3_guard.store(false, .release);
    try self.ensureV3VerifierLocked(cfg);

    const v = &self.v3_verifier.?;
    const verified = try v.verifyAndDecrypt(allocator, headers, body);
    // 只释放解析树；明文所有权转移给调用方（VerifiedNotify.deinit 会连
    // 明文一起释放，故不调用它）。
    defer verified.body.deinit();
    return verified.plaintext;
}

/// 惰性创建/按配置重建 verifier（须持 v3_guard）。测试先调用它再向
/// `v3_verifier.?` 注入 mock transport，即可无网络跑通证书拉取路径。
pub fn ensureV3VerifierLocked(self: *PaymentService, cfg: zwechat.pay.v3.Config) !void {
    const needs_rebuild = if (self.v3_verifier) |*v|
        !std.mem.eql(u8, v.cfg.api_v3_key, cfg.api_v3_key) or
            !std.mem.eql(u8, v.cfg.mch_id, cfg.mch_id) or
            !std.mem.eql(u8, v.cfg.serial_no, cfg.serial_no) or
            !std.mem.eql(u8, v.cfg.private_key_pem, cfg.private_key_pem)
    else
        true;
    if (needs_rebuild) {
        if (self.v3_verifier) |*old| old.deinit();
        self.v3_verifier = zwechat.pay.v3.notify.NotifyVerifier.init(self.allocator, cfg);
    }
}

/// 释放驻留的 verifier（优雅停机/测试泄漏门禁用；不调用则随进程生命周期）。
pub fn deinitV3Verifier(self: *PaymentService) void {
    if (self.v3_verifier) |*v| {
        v.deinit();
        self.v3_verifier = null;
    }
}

/// Read a JSON string field from a `std.json.Value` object (type-safe).
fn objString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const field = v.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

fn genNonce(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var rand_bytes: [16]u8 = undefined;
    {
        var file = try std.Io.Dir.cwd().openFile(io, "/dev/urandom", .{});
        defer file.close(io);
        const read = try file.readPositionalAll(io, &rand_bytes, 0);
        if (read != rand_bytes.len) return error.Unexpected;
    }
    return std.fmt.allocPrint(allocator, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        rand_bytes[0],  rand_bytes[1],  rand_bytes[2],  rand_bytes[3],
        rand_bytes[4],  rand_bytes[5],  rand_bytes[6],  rand_bytes[7],
        rand_bytes[8],  rand_bytes[9],  rand_bytes[10], rand_bytes[11],
        rand_bytes[12], rand_bytes[13], rand_bytes[14], rand_bytes[15],
    });
}
