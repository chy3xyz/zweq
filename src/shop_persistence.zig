//! 商城持久层门面 —— schema graph、Client 与子域 Store 的聚合入口。
//!
//! 按域拆分布局（方法逐字搬运，零行为变更）：
//!   catalog/persistence.zig    分类 / 商品 / SKU 与库存、销量原语
//!   trade/persistence.zig      购物车 / 地址 / 订单 / 收藏 / 退款 / 评论
//!   marketing/persistence.zig  余额套餐 / 邀请有礼 / 拼团
//!   content/persistence.zig    webhook / 文章 / 门店
//!   <domain>/model.zig         zent schema + 行类型 Row / ListResult + API DTO
//! 本文件保持上层引用面稳定：persist.Xxx 行类型与 ShopStore.init 签名不变，
//! 方法调用从 store.xxx 迁移为 store.<domain>.xxx。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("apps/shop/model.zig");
const schema = @import("apps_core.zig").schema;
const catalog_model = @import("apps/shop/catalog/model.zig");
const trade_model = @import("apps/shop/trade/model.zig");
const marketing_model = @import("apps/shop/marketing/model.zig");
const content_model = @import("apps/shop/content/model.zig");

const graph = zent.codegen.graph.buildGraph(&.{ model.ShopCategory, model.ShopProduct, model.ShopProductSku, model.ShopCart, model.ShopAddress, model.ShopOrder, model.ShopOrderProduct, model.ShopRefund, model.ShopComment, model.ShopFavorite, model.ShopOutlet, model.ShopBalancePlan, model.ShopGroupon, model.ShopGrouponTeam, model.ShopInviteGift, model.ShopInviteRecord, model.ShopArticle, model.ShopWebhook, model.ShopPickupGuard });
pub const infos = graph.types;
pub const Client = schema.Client;
pub const ShopCategoryInfo = infos[0];
pub const ShopProductInfo = infos[1];
pub const ShopProductSkuInfo = infos[2];
pub const ShopCartInfo = infos[3];
pub const ShopAddressInfo = infos[4];
pub const ShopOrderInfo = infos[5];
pub const ShopOrderProductInfo = infos[6];
pub const ShopRefundInfo = infos[7];
pub const ShopCommentInfo = infos[8];
pub const ShopFavoriteInfo = infos[9];
pub const ShopOutletInfo = infos[10];
pub const ShopBalancePlanInfo = infos[11];
pub const ShopGrouponInfo = infos[12];
pub const ShopGrouponTeamInfo = infos[13];
pub const ShopInviteGiftInfo = infos[14];
pub const ShopInviteRecordInfo = infos[15];
pub const ShopArticleInfo = infos[16];
pub const ShopWebhookInfo = infos[17];
pub const ShopPickupGuardInfo = infos[18];

pub const CatalogStore = @import("apps/shop/catalog/persistence.zig").CatalogStore;
pub const MarketingStore = @import("apps/shop/marketing/persistence.zig").MarketingStore;
pub const ContentStore = @import("apps/shop/content/persistence.zig").ContentStore;

// ── 交易域持久层聚合（原 trade/persistence.zig 的 TradeStore，合并在顶部门面以便 import persistence.zig）─
pub const TradeStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    // ── cart ───────────────────────────────────────────
    const cart_ops = @import("apps/shop/trade/cart/persistence.zig").Ops(@This());
    pub const upsertCart = cart_ops.upsertCart;
    pub const listCarts = cart_ops.listCarts;
    pub const updateCartQuantity = cart_ops.updateCartQuantity;
    pub const deleteCart = cart_ops.deleteCart;

    // ── address ────────────────────────────────────────
    const address_ops = @import("apps/shop/trade/address/persistence.zig").Ops(@This());
    pub const createAddress = address_ops.createAddress;
    pub const listAddresses = address_ops.listAddresses;
    pub const getAddress = address_ops.getAddress;
    pub const deleteAddress = address_ops.deleteAddress;
    pub const setDefaultAddress = address_ops.setDefaultAddress;
    pub const updateAddress = address_ops.updateAddress;

    // ── order ──────────────────────────────────────────
    const order_ops = @import("apps/shop/trade/order/persistence.zig").Ops(@This());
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

    const order_state_ops = @import("apps/shop/trade/order/state_persistence.zig").Ops(@This());
    pub const updateOrderStatusOn = order_state_ops.updateOrderStatusOn;
    pub const updateOrderStatus = order_state_ops.updateOrderStatus;
    pub const markPaidOn = order_state_ops.markPaidOn;
    pub const cancelOrderOn = order_state_ops.cancelOrderOn;
    pub const pickupOrderOn = order_state_ops.pickupOrderOn;
    pub const updateOrderExpress = order_state_ops.updateOrderExpress;
    pub const listExpiredPending = order_state_ops.listExpiredPending;
    pub const restoreOrderStockOn = order_state_ops.restoreOrderStockOn;
    pub const restoreOrderStock = order_state_ops.restoreOrderStock;

    const order_stats_ops = @import("apps/shop/trade/order/stats_persistence.zig").Ops(@This());
    pub const countOrdersByStatus = order_stats_ops.countOrdersByStatus;
    pub const countOrdersByStatusOpenid = order_stats_ops.countOrdersByStatusOpenid;
    pub const sumPaidAmount = order_stats_ops.sumPaidAmount;

    const order_stock_ops = @import("apps/shop/trade/order/stock_persistence.zig").Ops(@This());
    pub const restoreSkuStockOn = order_stock_ops.restoreSkuStockOn;
    pub const restoreSkuStock = order_stock_ops.restoreSkuStock;
    pub const subtractProductSalesOn = order_stock_ops.subtractProductSalesOn;
    pub const subtractProductSales = order_stock_ops.subtractProductSales;

    const order_pickup_ops = @import("apps/shop/trade/order/pickup_persistence.zig").Ops(@This());
    pub const pickupLocked = order_pickup_ops.pickupLocked;
    pub const pickupFail = order_pickup_ops.pickupFail;
    pub const pickupReset = order_pickup_ops.pickupReset;

    // ── refund ─────────────────────────────────────────
    const refund_ops = @import("apps/shop/trade/refund/persistence.zig").Ops(@This());
    pub const createRefund = refund_ops.createRefund;
    pub const getRefundByOrder = refund_ops.getRefundByOrder;
    pub const listRefunds = refund_ops.listRefunds;
    pub const listRefundsByOpenid = refund_ops.listRefundsByOpenid;
    pub const auditRefundOn = refund_ops.auditRefundOn;
    pub const auditRefund = refund_ops.auditRefund;
    pub const getRefundByIdOn = refund_ops.getRefundByIdOn;

    // ── comment ────────────────────────────────────────
    const comment_ops = @import("apps/shop/trade/comment/persistence.zig").Ops(@This());
    pub const getCommentByOrderProduct = comment_ops.getCommentByOrderProduct;
    pub const createComment = comment_ops.createComment;
    pub const listCommentsByProduct = comment_ops.listCommentsByProduct;

    // ── favorite ───────────────────────────────────────
    const favorite_ops = @import("apps/shop/trade/favorite/persistence.zig").Ops(@This());
    pub const favorite = favorite_ops.favorite;
    pub const isFavorite = favorite_ops.isFavorite;
    pub const unfavorite = favorite_ops.unfavorite;
    pub const listFavorites = favorite_ops.listFavorites;
};

// 行类型再导出：调用方 persist.ShopXxxRow 引用保持不变（定义在 <domain>/model.zig）。
pub const ShopCategoryRow = catalog_model.ShopCategoryRow;
pub const ShopProductRow = catalog_model.ShopProductRow;
pub const ShopSkuRow = catalog_model.ShopSkuRow;
pub const CategoryListResult = catalog_model.CategoryListResult;
pub const ProductListResult = catalog_model.ProductListResult;
pub const ShopCartRow = trade_model.ShopCartRow;
pub const ShopAddressRow = trade_model.ShopAddressRow;
pub const ShopOrderRow = trade_model.ShopOrderRow;
pub const ShopOrderProductRow = trade_model.ShopOrderProductRow;
pub const OrderListResult = trade_model.OrderListResult;
pub const ShopRefundRow = trade_model.ShopRefundRow;
pub const ShopCommentRow = trade_model.ShopCommentRow;
pub const RefundListResult = trade_model.RefundListResult;
pub const ShopFavoriteRow = trade_model.ShopFavoriteRow;
pub const ShopOutletRow = content_model.ShopOutletRow;
pub const ShopBalancePlanRow = marketing_model.ShopBalancePlanRow;
pub const ShopGrouponRow = marketing_model.ShopGrouponRow;
pub const ShopGrouponTeamRow = marketing_model.ShopGrouponTeamRow;
pub const ShopInviteGiftRow = marketing_model.ShopInviteGiftRow;
pub const ShopInviteRecordRow = marketing_model.ShopInviteRecordRow;
pub const ShopArticleRow = content_model.ShopArticleRow;
pub const ArticleListResult = content_model.ArticleListResult;
pub const ShopWebhookRow = content_model.ShopWebhookRow;

/// 聚合门面：allocator / client 字段语义与拆分前一致；子域分别挂在
/// .catalog / .trade / .marketing / .content 下。
pub const ShopStore = struct {
    allocator: std.mem.Allocator,
    client: Client,
    catalog: CatalogStore,
    trade: TradeStore,
    marketing: MarketingStore,
    content: ContentStore,

    pub fn init(allocator: std.mem.Allocator, client: Client) ShopStore {
        return .{
            .allocator = allocator,
            .client = client,
            .catalog = .{ .allocator = allocator, .client = client },
            .trade = .{ .allocator = allocator, .client = client },
            .marketing = .{ .allocator = allocator, .client = client },
            .content = .{ .allocator = allocator, .client = client },
        };
    }
};
