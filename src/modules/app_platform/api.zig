//! app_platform 组合层 API 门面 —— 把各子域的 Mixin 汇总为单一稳定公开入口。
//!
//! app_runtime 通过本文件（Module.public 声明）组合各能力组 handler，
//! 不再逐个 import 子域 api_*.zig（audit b8 只认默认 api.zig 文件名）。

pub const shared = @import("kernel/api_shared.zig");
pub const apps = @import("apps/api_apps.zig");
pub const market = @import("market/api_market.zig");
pub const modules = @import("modules/api_modules.zig");
pub const plans = @import("plans/api_plans.zig");
pub const orders = @import("orders/api_orders.zig");
