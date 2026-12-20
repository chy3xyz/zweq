//! 交易域 · 订单子域 API 聚合出口 —— C 端订单 / 管理端 / 支付三条 handler 切片按原名混入。

const customer = @import("api_customer.zig");
const admin = @import("api_admin.zig");
const pay = @import("api_pay.zig");

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const h_customer = customer.Mixin(ApiT);
        const h_admin = admin.Mixin(ApiT);
        const h_pay = pay.Mixin(ApiT);

        pub const orderCreate = h_customer.orderCreate;
        pub const orderList = h_customer.orderList;
        pub const orderOverview = h_customer.orderOverview;
        pub const orderSummaries = h_customer.orderSummaries;
        pub const orderDetail = h_customer.orderDetail;
        pub const orderCancel = h_customer.orderCancel;
        pub const orderConfirm = h_customer.orderConfirm;
        pub const adminOrders = h_admin.adminOrders;
        pub const adminShip = h_admin.adminShip;
        pub const adminStats = h_admin.adminStats;
        pub const orderPickup = h_admin.orderPickup;
        pub const orderPayParams = h_pay.orderPayParams;
        pub const orderPayComplete = h_pay.orderPayComplete;
    };
}
