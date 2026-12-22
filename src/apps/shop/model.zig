//! 商城模型聚合出口 —— 19 个 zent schema 的 re-export。
//!
//! 定义按域拆分在 <domain>/model.zig（zent schema + 持久层行类型 + API DTO）；
//! 本文件保持 `shop_model.ShopXxx` 的引用面与声明顺序不变（schema.zig 的
//! shop_graph 与 persistence.zig 的 graph 都按这个顺序建图）。

const catalog_model = @import("catalog/model.zig");
const trade_model = @import("trade_model.zig");
const content_model = @import("content/model.zig");
const marketing_model = @import("marketing/model.zig");

// ── catalog ─────────────────────────────────────────────
pub const ShopCategory = catalog_model.ShopCategory;
pub const ShopProduct = catalog_model.ShopProduct;
pub const ShopProductSku = catalog_model.ShopProductSku;

// ── trade ───────────────────────────────────────────────
pub const ShopCart = trade_model.ShopCart;
pub const ShopAddress = trade_model.ShopAddress;
pub const ShopOrder = trade_model.ShopOrder;
pub const ShopOrderProduct = trade_model.ShopOrderProduct;
pub const ShopRefund = trade_model.ShopRefund;
pub const ShopComment = trade_model.ShopComment;
pub const ShopFavorite = trade_model.ShopFavorite;

// ── content ─────────────────────────────────────────────
pub const ShopOutlet = content_model.ShopOutlet;

// ── marketing ───────────────────────────────────────────
pub const ShopBalancePlan = marketing_model.ShopBalancePlan;
pub const ShopGroupon = marketing_model.ShopGroupon;
pub const ShopGrouponTeam = marketing_model.ShopGrouponTeam;
pub const ShopInviteGift = marketing_model.ShopInviteGift;
pub const ShopInviteRecord = marketing_model.ShopInviteRecord;

// ── content（续）────────────────────────────────────────
pub const ShopArticle = content_model.ShopArticle;
pub const ShopWebhook = content_model.ShopWebhook;

// ── trade（续）──────────────────────────────────────────
pub const ShopPickupGuard = trade_model.ShopPickupGuard;
