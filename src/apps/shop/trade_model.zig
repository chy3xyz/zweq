//! 交易域模型聚合出口 —— 按子域（cart / address / order / refund / comment / favorite）
//! 再导出 zent schema / 持久层行类型 / API DTO（原名与声明面不变）。

const cart = @import("trade/cart/model.zig");
const address = @import("trade/address/model.zig");
const order = @import("trade/order/model.zig");
const refund = @import("trade/refund/model.zig");
const comment = @import("trade/comment/model.zig");
const favorite = @import("trade/favorite/model.zig");

// ── cart ───────────────────────────────────────────────
pub const ShopCart = cart.ShopCart;
pub const ShopCartRow = cart.ShopCartRow;
pub const CartAddReq = cart.CartAddReq;
pub const CartDto = cart.CartDto;
pub const toCartDto = cart.toCartDto;

// ── address ────────────────────────────────────────────
pub const ShopAddress = address.ShopAddress;
pub const ShopAddressRow = address.ShopAddressRow;
pub const AddressReq = address.AddressReq;
pub const AddressDto = address.AddressDto;
pub const toAddressDto = address.toAddressDto;

// ── order ──────────────────────────────────────────────
pub const ShopOrder = order.ShopOrder;
pub const ShopOrderProduct = order.ShopOrderProduct;
pub const ShopPickupGuard = order.ShopPickupGuard;
pub const ShopOrderRow = order.ShopOrderRow;
pub const ShopOrderProductRow = order.ShopOrderProductRow;
pub const OrderListResult = order.OrderListResult;
pub const PickupReq = order.PickupReq;
pub const OrderItemReq = order.OrderItemReq;
pub const OrderCreateReq = order.OrderCreateReq;
pub const ShipReq = order.ShipReq;
pub const OrderSummaryDto = order.OrderSummaryDto;
pub const OrderDto = order.OrderDto;
pub const toOrderDto = order.toOrderDto;
pub const OrderProductDto = order.OrderProductDto;
pub const toOrderProductDto = order.toOrderProductDto;

// ── refund ─────────────────────────────────────────────
pub const ShopRefund = refund.ShopRefund;
pub const ShopRefundRow = refund.ShopRefundRow;
pub const RefundListResult = refund.RefundListResult;
pub const RefundApplyReq = refund.RefundApplyReq;
pub const RefundAuditReq = refund.RefundAuditReq;
pub const RefundDto = refund.RefundDto;
pub const toRefundDto = refund.toRefundDto;

// ── comment ────────────────────────────────────────────
pub const ShopComment = comment.ShopComment;
pub const ShopCommentRow = comment.ShopCommentRow;
pub const CommentReq = comment.CommentReq;
pub const CommentDto = comment.CommentDto;
pub const toCommentDto = comment.toCommentDto;

// ── favorite ───────────────────────────────────────────
pub const ShopFavorite = favorite.ShopFavorite;
pub const ShopFavoriteRow = favorite.ShopFavoriteRow;
pub const FavoriteReq = favorite.FavoriteReq;
pub const FavoriteDto = favorite.FavoriteDto;
pub const toFavoriteDto = favorite.toFavoriteDto;
