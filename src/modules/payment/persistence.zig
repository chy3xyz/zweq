//! payment persistence — compatibility facade：正身已移到 composition root（src/payment_persistence.zig，zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（payment.persistence.*）不变；方法正文按子域分在 <domain>/persistence.zig。
const impl = @import("../../payment_persistence.zig");

pub const infos = impl.infos;
pub const Client = impl.Client;
pub const WalletInfo = impl.WalletInfo;
pub const RechargeOrderInfo = impl.RechargeOrderInfo;
pub const WithdrawInfo = impl.WithdrawInfo;
pub const WalletRow = impl.WalletRow;
pub const RechargeOrderRow = impl.RechargeOrderRow;
pub const RechargeOrderListResult = impl.RechargeOrderListResult;
pub const WithdrawRow = impl.WithdrawRow;
pub const WithdrawListResult = impl.WithdrawListResult;
pub const PaymentStore = impl.PaymentStore;
