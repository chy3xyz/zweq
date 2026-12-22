//! payment 模型聚合出口 —— 3 个 zent schema 的 re-export。
//!
//! 定义按子域拆分在 <domain>/model.zig（wallet / recharge / withdraw）；本文件保持
//! `payment.model.*` 的引用面与声明顺序不变（schema.zig 的 payment_graph 按此建图）。

const wallet_model = @import("wallet/model.zig");
const recharge_model = @import("recharge/model.zig");
const withdraw_model = @import("withdraw/model.zig");

pub const Wallet = wallet_model.Wallet;
pub const RechargeOrder = recharge_model.RechargeOrder;
pub const Withdraw = withdraw_model.Withdraw;
