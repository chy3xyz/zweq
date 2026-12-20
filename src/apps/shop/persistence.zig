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
const model = @import("model.zig");
const schema = @import("../core.zig").schema;
const catalog_model = @import("catalog/model.zig");
const trade_model = @import("trade/model.zig");
const marketing_model = @import("marketing/model.zig");
const content_model = @import("content/model.zig");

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

pub const CatalogStore = @import("catalog/persistence.zig").CatalogStore;
pub const TradeStore = @import("trade/persistence.zig").TradeStore;
pub const MarketingStore = @import("marketing/persistence.zig").MarketingStore;
pub const ContentStore = @import("content/persistence.zig").ContentStore;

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
