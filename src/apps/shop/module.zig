//! ZigModu module `shop` — 商城。
//!
//! `domains`：子域边界（modulith，zmodu 0.43.20+）。声明是唯一事实来源：
//! zmodu.modulith.verify / zmodu doctor 校验「跨子域 import 必须 allowed 且只走 public」
//! 与 `.owns` 的 schema 归属；语义/新增域流程见 docs/MODULITH.md。
//!
//! 聚合层（组合根）在 module 根：api.zig / service.zig / persistence.zig / model.zig /
//! trade_api.zig / trade_service.zig / trade_model.zig。它们可以
//! import 任意子域；子域之间不能（除非 allowed），且只能走对方的 public 文件。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "shop",
    .description = "商城（商品/购物车/订单/退款）",
    .dependencies = &.{ "audit", "coupon", "distribution", "member", "member_card", "payment", "setting", "user" }, // task 经 composition root src/shop_service.zig 注入
    .allowed_dependencies = &.{ "audit", "coupon", "distribution", "member", "member_card", "payment", "setting", "user" },
    // 事件契约（声明性）：支付成功后 trade/order/service 向注入的 TypedEventBus(OrderPaidEvent) 发布；
    // 该 bus 由 composition root（wiring_services.zig）创建/订阅，不是 app.eventBus 站点，
    // zmodu 0.44.0 的 event-undeclared 扫描仍只按 eventBus(...) 站点归属、不覆盖；此处声明为契约文档（未来迁移到 app.eventBus 即受校验）。
    .publishes = &.{"OrderPaidEvent"},
    .is_internal = false,
    // zmodu 0.43.21：trade/ 是聚合（组合）目录，只能组合各子域的公开面。
    .aggregate = &.{"trade"},
    .domains = &.{
        .{
            .name = "catalog",
            .path = "catalog",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "ShopCategory", "ShopProduct", "ShopProductSku" },
        },
        .{
            .name = "content",
            .path = "content",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "ShopOutlet", "ShopArticle", "ShopWebhook" },
        },
        .{
            .name = "marketing",
            .path = "marketing",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "ShopBalancePlan", "ShopGroupon", "ShopGrouponTeam", "ShopInviteGift", "ShopInviteRecord" },
        },
        .{
            .name = "trade.cart",
            .path = "trade/cart",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"ShopCart"},
        },
        .{
            .name = "trade.address",
            .path = "trade/address",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"ShopAddress"},
        },
        .{
            .name = "trade.order",
            .path = "trade/order",
            .public = &.{ "service.zig", "api.zig", "model.zig", "query_service.zig" },
            .owns = &.{ "ShopOrder", "ShopOrderProduct", "ShopPickupGuard" },
        },
        .{
            .name = "trade.refund",
            .path = "trade/refund",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"ShopRefund"},
        },
        .{
            .name = "trade.comment",
            .path = "trade/comment",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"ShopComment"},
        },
        .{
            .name = "trade.favorite",
            .path = "trade/favorite",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"ShopFavorite"},
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
