//! 交易域持久层聚合出口 —— TradeStore 宿主 + 按子域（cart / address / order / refund / comment / favorite）
//! 的 `Ops(TradeStore)` 方法桥接（方法正文逐字搬运）。
//!
//! TradeStore 持有独立的 allocator/client 拷贝（Client 内部 driver 为共享句柄，
//! 多份值拷贝指向同一连接与 PreparedCache，与拆分前行为一致）。

const std = @import("std");
const persist = @import("../persistence.zig");
const Client = persist.Client;

pub const TradeStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    // ── cart ───────────────────────────────────────────
    const cart_ops = @import("cart/persistence.zig").Ops(@This());
    pub const upsertCart = cart_ops.upsertCart;
    pub const listCarts = cart_ops.listCarts;
    pub const updateCartQuantity = cart_ops.updateCartQuantity;
    pub const deleteCart = cart_ops.deleteCart;

    // ── address ────────────────────────────────────────
    const address_ops = @import("address/persistence.zig").Ops(@This());
    pub const createAddress = address_ops.createAddress;
    pub const listAddresses = address_ops.listAddresses;
    pub const getAddress = address_ops.getAddress;
    pub const deleteAddress = address_ops.deleteAddress;
    pub const setDefaultAddress = address_ops.setDefaultAddress;
    pub const updateAddress = address_ops.updateAddress;

    // ── order ──────────────────────────────────────────
    const order_ops = @import("order/persistence.zig").Ops(@This());
    pub const createOrder = order_ops.createOrder;
    pub const createOrderProduct = order_ops.createOrderProduct;
    pub const getByClientTradeNo = order_ops.getByClientTradeNo;
    pub const getOrder = order_ops.getOrder;
    pub const listOrders = order_ops.listOrders;
    pub const listOrdersBudget = order_ops.listOrdersBudget;
    pub const listOrderProductsOn = order_ops.listOrderProductsOn;
    pub const listOrderProducts = order_ops.listOrderProducts;
    pub const listOrderProductsByIds = order_ops.listOrderProductsByIds;
    pub const getOrderProduct = order_ops.getOrderProduct;

    const order_state_ops = @import("order/state_persistence.zig").Ops(@This());
    pub const updateOrderStatusOn = order_state_ops.updateOrderStatusOn;
    pub const updateOrderStatus = order_state_ops.updateOrderStatus;
    pub const markPaidOn = order_state_ops.markPaidOn;
    pub const cancelOrderOn = order_state_ops.cancelOrderOn;
    pub const pickupOrderOn = order_state_ops.pickupOrderOn;
    pub const updateOrderExpress = order_state_ops.updateOrderExpress;
    pub const listExpiredPending = order_state_ops.listExpiredPending;
    pub const restoreOrderStockOn = order_state_ops.restoreOrderStockOn;
    pub const restoreOrderStock = order_state_ops.restoreOrderStock;

    const order_stats_ops = @import("order/stats_persistence.zig").Ops(@This());
    pub const countOrdersByStatus = order_stats_ops.countOrdersByStatus;
    pub const countOrdersByStatusOpenid = order_stats_ops.countOrdersByStatusOpenid;
    pub const sumPaidAmount = order_stats_ops.sumPaidAmount;

    const order_stock_ops = @import("order/stock_persistence.zig").Ops(@This());
    pub const restoreSkuStockOn = order_stock_ops.restoreSkuStockOn;
    pub const restoreSkuStock = order_stock_ops.restoreSkuStock;
    pub const subtractProductSalesOn = order_stock_ops.subtractProductSalesOn;
    pub const subtractProductSales = order_stock_ops.subtractProductSales;

    const order_pickup_ops = @import("order/pickup_persistence.zig").Ops(@This());
    pub const pickupLocked = order_pickup_ops.pickupLocked;
    pub const pickupFail = order_pickup_ops.pickupFail;
    pub const pickupReset = order_pickup_ops.pickupReset;

    // ── refund ─────────────────────────────────────────
    const refund_ops = @import("refund/persistence.zig").Ops(@This());
    pub const createRefund = refund_ops.createRefund;
    pub const getRefundByOrder = refund_ops.getRefundByOrder;
    pub const listRefunds = refund_ops.listRefunds;
    pub const listRefundsByOpenid = refund_ops.listRefundsByOpenid;
    pub const auditRefundOn = refund_ops.auditRefundOn;
    pub const auditRefund = refund_ops.auditRefund;
    pub const getRefundByIdOn = refund_ops.getRefundByIdOn;

    // ── comment ────────────────────────────────────────
    const comment_ops = @import("comment/persistence.zig").Ops(@This());
    pub const getCommentByOrderProduct = comment_ops.getCommentByOrderProduct;
    pub const createComment = comment_ops.createComment;
    pub const listCommentsByProduct = comment_ops.listCommentsByProduct;

    // ── favorite ───────────────────────────────────────
    const favorite_ops = @import("favorite/persistence.zig").Ops(@This());
    pub const favorite = favorite_ops.favorite;
    pub const isFavorite = favorite_ops.isFavorite;
    pub const unfavorite = favorite_ops.unfavorite;
    pub const listFavorites = favorite_ops.listFavorites;
};
