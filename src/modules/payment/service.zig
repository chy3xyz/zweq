//! payment service — compatibility facade：正身已移到 composition root（src/payment_service.zig，zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（payment.service.*）不变；方法正文按子域分在 wallet|recharge|withdraw/service.zig。
const impl = @import("../../payment_service.zig");

pub const WalletRow = impl.WalletRow;
pub const RechargeOrderRow = impl.RechargeOrderRow;
pub const RechargeOrderListResult = impl.RechargeOrderListResult;
pub const WithdrawRow = impl.WithdrawRow;
pub const WithdrawListResult = impl.WithdrawListResult;
pub const PaymentError = impl.PaymentError;
pub const PayConfig = impl.PayConfig;
pub const PayV2Config = impl.PayV2Config;
pub const PrepayRequest = impl.PrepayRequest;
pub const JsapiPayParams = impl.JsapiPayParams;
pub const PaymentService = impl.PaymentService;
