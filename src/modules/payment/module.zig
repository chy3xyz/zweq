//! ZigModu module `payment` — recharge orders, wallet, withdraws.
//!
//! `domains`：子域边界（modulith，zmodu 0.43.21）。声明是唯一事实来源：
//! zmodu.modulith.verify / zmodu doctor 校验「跨子域 import 必须 allowed 且只走 public」
//! 与 `.owns` 的 schema 归属；语义/新增域流程见 docs/MODULITH.md。
//!
//! 子域：wallet（钱包账本 / 余额支付）/ recharge（充值订单 + 微信支付 v2/v3 网关）
//! / withdraw（提现申请与记录 + 企业付款 / 商家转账）。共享内核在 composition root（src/payment_service.zig /
//! src/payment_persistence.zig）；module 根只留组合文件（api/model/service/persistence）。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "payment",
    .description = "recharge orders, member wallet, withdraws",
    .dependencies = &.{ "audit", "setting", "user" },
    .allowed_dependencies = &.{ "audit", "setting", "user" },
    .is_internal = false,
    .domains = &.{
        .{
            .name = "wallet",
            .path = "wallet",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"Wallet"},
        },
        .{
            .name = "recharge",
            .path = "recharge",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"RechargeOrder"},
        },
        .{
            .name = "withdraw",
            .path = "withdraw",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"Withdraw"},
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
