//! wallet 子域服务：余额支付 / 钱包余额查询（方法正文逐字搬运自原 payment/service.zig；
//! 钱包账本持久层方法在 wallet/persistence.zig）。宿主 PaymentService 在 composition root。

const db_mod = @import("../../../db.zig");
const host = @import("../../../payment_service.zig");

const PaymentService = host.PaymentService;
const PaymentError = host.PaymentError;
const WalletRow = host.WalletRow;

/// 余额支付：原子扣减钱包，余额不足返回 false。
pub fn payWithBalance(self: *PaymentService, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64) PaymentError!bool {
    if (amount <= 0) return error.InvalidAmount;
    return self.store.debitWallet(self.allocator, tenant_id, account_id, fan_id, amount, self.now()) catch false;
}

pub fn walletBalance(self: *PaymentService, tenant_id: i64, account_id: i64, fan_id: i64) PaymentError!?WalletRow {
    return self.store.getWallet(tenant_id, account_id, fan_id) catch |db_err| return db_mod.toServiceError(db_err);
}
