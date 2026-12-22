//! 交易域 API 聚合出口 —— 按子域（cart / address / order / refund / comment / favorite）混入 handler。
//!
//! 每个子域 `<domain>/api.zig` 提供 `Mixin(comptime ApiT: type)`；此处按 handler 原名再导出，
//! `shop/api.zig` 的 `h_trade.xxx` 引用面（31 个 handler）不变。

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const h_cart = @import("trade/cart/api.zig").Mixin(ApiT);
        const h_address = @import("trade/address/api.zig").Mixin(ApiT);
        const h_order = @import("trade/order/api.zig").Mixin(ApiT);
        const h_refund = @import("trade/refund/api.zig").Mixin(ApiT);
        const h_comment = @import("trade/comment/api.zig").Mixin(ApiT);
        const h_favorite = @import("trade/favorite/api.zig").Mixin(ApiT);

        pub const cartAdd = h_cart.cartAdd;
        pub const cartList = h_cart.cartList;
        pub const cartUpdate = h_cart.cartUpdate;
        pub const cartDelete = h_cart.cartDelete;
        pub const addressCreate = h_address.addressCreate;
        pub const addressList = h_address.addressList;
        pub const addressUpdate = h_address.addressUpdate;
        pub const addressDelete = h_address.addressDelete;
        pub const addressSetDefault = h_address.addressSetDefault;
        pub const orderCreate = h_order.orderCreate;
        pub const orderList = h_order.orderList;
        pub const orderOverview = h_order.orderOverview;
        pub const orderSummaries = h_order.orderSummaries;
        pub const orderDetail = h_order.orderDetail;
        pub const orderCancel = h_order.orderCancel;
        pub const orderConfirm = h_order.orderConfirm;
        pub const adminOrders = h_order.adminOrders;
        pub const adminShip = h_order.adminShip;
        pub const adminStats = h_order.adminStats;
        pub const orderPickup = h_order.orderPickup;
        pub const orderPayParams = h_order.orderPayParams;
        pub const orderPayComplete = h_order.orderPayComplete;
        pub const refundApply = h_refund.refundApply;
        pub const refundByOrder = h_refund.refundByOrder;
        pub const adminRefunds = h_refund.adminRefunds;
        pub const adminRefundAudit = h_refund.adminRefundAudit;
        pub const productComments = h_comment.productComments;
        pub const commentCreate = h_comment.commentCreate;
        pub const favoriteAdd = h_favorite.favoriteAdd;
        pub const favoriteList = h_favorite.favoriteList;
        pub const favoriteDelete = h_favorite.favoriteDelete;
    };
}
