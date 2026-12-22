//! payment 共享持久层内核（composition root）—— 钱包 / 充值订单 / 提现。
//!
//! 正身类型（Client / infos / 行类型）在 src/ 顶层（zmodu composition root）：
//! 子域（wallet / recharge / withdraw）只能 import 本文件，不能 import 组合层；
//! 原 `payment/persistence.zig` 保留为 re-export 门面，`payment.persistence.*` 引用面不变。
//! 方法按子域分在 <domain>/persistence.zig（`Ops(comptime Store: type)` 方法组），
//! 此处按原名桥接。

const std = @import("std");
const zent = @import("zent");
const schema = @import("schema.zig");
const wallet_model = @import("modules/payment/wallet/model.zig");
const recharge_model = @import("modules/payment/recharge/model.zig");
const withdraw_model = @import("modules/payment/withdraw/model.zig");

const graph = zent.codegen.graph.buildGraph(&.{ wallet_model.Wallet, recharge_model.RechargeOrder, withdraw_model.Withdraw });
pub const infos = graph.types;
/// Shared, application-wide typed client (all schemas registered in schema.zig).
pub const Client = schema.Client;
pub const WalletInfo = infos[0];
pub const RechargeOrderInfo = infos[1];
pub const WithdrawInfo = infos[2];

pub const WalletRow = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    fan_id: i64,
    balance: []const u8,
    updated_at: i64,

    pub fn free(self: WalletRow, allocator: std.mem.Allocator) void {
        allocator.free(self.balance);
    }
};

pub const RechargeOrderRow = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    order_no: []const u8,
    fan_id: i64,
    amount: []const u8,
    channel: []const u8,
    status: []const u8,
    paid_at: i64,
    created_at: i64,

    pub fn free(self: RechargeOrderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.order_no);
        allocator.free(self.amount);
        allocator.free(self.channel);
        allocator.free(self.status);
    }
};

pub const RechargeOrderListResult = struct {
    items: []RechargeOrderRow,
    total: i64,

    pub fn free(self: *RechargeOrderListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const WithdrawRow = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    fan_id: i64,
    amount: []const u8,
    status: []const u8,
    created_at: i64,

    pub fn free(self: WithdrawRow, allocator: std.mem.Allocator) void {
        allocator.free(self.amount);
        allocator.free(self.status);
    }
};

pub const WithdrawListResult = struct {
    items: []WithdrawRow,
    total: i64,

    pub fn free(self: *WithdrawListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const PaymentStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) PaymentStore {
        return .{ .allocator = allocator, .client = client };
    }

    // ── Wallet（方法正文见 wallet/persistence.zig）────────────────────
    const wallet_ops = @import("modules/payment/wallet/persistence.zig").Ops(@This());
    pub const getWallet = wallet_ops.getWallet;
    pub const getWalletOn = wallet_ops.getWalletOn;
    pub const ensureWallet = wallet_ops.ensureWallet;
    pub const ensureWalletOn = wallet_ops.ensureWalletOn;
    pub const debitWallet = wallet_ops.debitWallet;
    pub const creditWallet = wallet_ops.creditWallet;
    pub const creditWalletOn = wallet_ops.creditWalletOn;

    // ── RechargeOrder（方法正文见 recharge/persistence.zig）────────────
    const recharge_ops = @import("modules/payment/recharge/persistence.zig").Ops(@This());
    pub const createOrder = recharge_ops.createOrder;
    pub const getOrderByNoAny = recharge_ops.getOrderByNoAny;
    pub const getOrderByNo = recharge_ops.getOrderByNo;
    pub const getOrderByNoOn = recharge_ops.getOrderByNoOn;
    pub const markOrderPaid = recharge_ops.markOrderPaid;
    pub const markOrderPaidOn = recharge_ops.markOrderPaidOn;
    pub const listOrders = recharge_ops.listOrders;
    pub const listOrdersBudget = recharge_ops.listOrdersBudget;

    // ── Withdraw（方法正文见 withdraw/persistence.zig）──────────────────
    const withdraw_ops = @import("modules/payment/withdraw/persistence.zig").Ops(@This());
    pub const createWithdraw = withdraw_ops.createWithdraw;
    pub const listWithdraws = withdraw_ops.listWithdraws;
    pub const listWithdrawsBudget = withdraw_ops.listWithdrawsBudget;
};
