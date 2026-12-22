//! 交易域 · 订单子域模型：ShopOrder / ShopOrderProduct / ShopPickupGuard schema、行类型与订单 DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 订单。status: 0=待支付 1=已支付 2=已发货 3=已完成 4=已取消。
/// 支付走 payment 模块（mock 渠道即时入账 / v3 微信支付）。
pub const ShopOrder = Schema("ShopOrder", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("order_no"),
        field.String("client_trade_no").Default(""), // 幂等键（调用方幂等单号）
        field.String("openid"),
        field.Decimal("total_amount").Default("0"), // 商品总额（分）
        field.Decimal("pay_amount").Default("0"), // 实付（分）
        field.Int("status").Default(0),
        field.String("address_json").Default("{}"),
        field.String("express_company").Default(""),
        field.String("express_no").Default(""),
        field.Int("paid_at").Default(0),
        // 自提：pickup_type: delivery|self；pickup_code 核销码；store_id 门店
        field.String("pickup_type").Default("delivery"),
        field.String("pickup_code").Default(""),
        field.Int("store_id").Default(0),
        // 拼团：groupon_team_id>0 表示拼团订单
        field.Int("groupon_team_id").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_order_tenant_openid_at", &.{ "tenant_id", "openid", "created_at" }),
        index.Named("idx_shop_order_tenant_acct_at", &.{ "tenant_id", "account_id", "created_at" }),
        index.Named("idx_shop_order_tenant_status", &.{ "tenant_id", "status" }),
        index.Named("idx_shop_order_tenant_client_trade", &.{ "tenant_id", "client_trade_no" }),
        index.Named("idx_shop_order_tenant_pickup_code", &.{ "tenant_id", "pickup_code" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 订单商品快照（下单时固化名称/图/价）。
pub const ShopOrderProduct = Schema("ShopOrderProduct", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("order_id"),
        field.Int("product_id"),
        field.Int("sku_id"),
        field.String("name"),
        field.String("image").Default(""),
        field.String("spec_json").Default("[]"),
        field.Decimal("price").Default("0"),
        field.Int("quantity").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_order_product_order", &.{"order_id"}),
        index.Named("idx_shop_order_product_product", &.{"product_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 自提核销防暴力（跨实例）：按订单记连续失败次数与冷却截止时间。
/// 取代原进程内 PickupGuard —— 多实例下每实例各计各的，防护按实例数被稀释；
/// 落库后所有实例共享同一计数，进程重启也不再清零（语义仍是限速，不是封禁名单）。
/// UNIQUE (order_id) —— 并发首次失败时靠唯一索引去重（先 UPDATE 自增，未命中再 INSERT）。
pub const ShopPickupGuard = Schema("ShopPickupGuard", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("order_id"),
        field.Int("fails").Default(0),
        field.Int("locked_until").Default(0),
    },
    .indexes = &.{
        index.Fields(&.{"order_id"}).Unique(),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopOrderRow = struct {
    id: i64,
    account_id: i64,
    order_no: []const u8,
    client_trade_no: []const u8,
    openid: []const u8,
    total_amount: []const u8,
    pay_amount: []const u8,
    status: i64,
    address_json: []const u8,
    express_company: []const u8,
    express_no: []const u8,
    paid_at: i64,
    pickup_type: []const u8,
    pickup_code: []const u8,
    store_id: i64,
    groupon_team_id: i64,
    created_at: i64,

    pub fn free(self: ShopOrderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.order_no);
        allocator.free(self.client_trade_no);
        allocator.free(self.openid);
        allocator.free(self.total_amount);
        allocator.free(self.pay_amount);
        allocator.free(self.address_json);
        allocator.free(self.express_company);
        allocator.free(self.express_no);
        allocator.free(self.pickup_type);
        allocator.free(self.pickup_code);
    }
};

pub const ShopOrderProductRow = struct {
    id: i64,
    order_id: i64,
    product_id: i64,
    sku_id: i64,
    name: []const u8,
    image: []const u8,
    spec_json: []const u8,
    price: []const u8,
    quantity: i64,
    created_at: i64,

    pub fn free(self: ShopOrderProductRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.image);
        allocator.free(self.spec_json);
        allocator.free(self.price);
    }
};

pub const OrderListResult = struct {
    items: []ShopOrderRow,
    total: i64,

    pub fn free(self: *OrderListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const PickupReq = struct {
    code: []const u8,
};

pub const OrderItemReq = service.OrderItemInput;

pub const OrderCreateReq = struct {
    account_id: i64,
    openid: []const u8,
    address_id: i64,
    items: []const OrderItemReq,
    coupon_code: []const u8 = "",
    client_trade_no: []const u8 = "",
    pay_type: []const u8 = "",
    pickup_store_id: i64 = 0,
    remark: []const u8 = "",
};

pub const ShipReq = struct {
    company: []const u8,
    no: []const u8,
};

pub const OrderSummaryDto = struct {
    order_id: i64,
    cover_image: []const u8,
    item_count: i64,
    summary: []const u8,
};

pub const OrderDto = struct {
    id: i64,
    account_id: i64,
    order_no: []const u8,
    openid: []const u8,
    total_amount: i64,
    pay_amount: i64,
    status: i64,
    address_json: []const u8,
    express_company: []const u8,
    express_no: []const u8,
    pickup_type: []const u8,
    pickup_code: []const u8,
    store_id: i64,
    paid_at: i64,
    created_at: i64,
};

pub fn toOrderDto(row: service.ShopOrderRow) OrderDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .order_no = row.order_no,
        .openid = row.openid,
        .total_amount = std.fmt.parseInt(i64, row.total_amount, 10) catch 0,
        .pay_amount = std.fmt.parseInt(i64, row.pay_amount, 10) catch 0,
        .status = row.status,
        .address_json = row.address_json,
        .express_company = row.express_company,
        .express_no = row.express_no,
        .pickup_type = row.pickup_type,
        .pickup_code = row.pickup_code,
        .store_id = row.store_id,
        .paid_at = row.paid_at,
        .created_at = row.created_at,
    };
}

pub const OrderProductDto = struct {
    id: i64,
    order_id: i64,
    product_id: i64,
    sku_id: i64,
    name: []const u8,
    image: []const u8,
    spec_json: []const u8,
    price: i64,
    quantity: i64,
    created_at: i64,
};

pub fn toOrderProductDto(row: service.ShopOrderProductRow) OrderProductDto {
    return .{
        .id = row.id,
        .order_id = row.order_id,
        .product_id = row.product_id,
        .sku_id = row.sku_id,
        .name = row.name,
        .image = row.image,
        .spec_json = row.spec_json,
        .price = std.fmt.parseInt(i64, row.price, 10) catch 0,
        .quantity = row.quantity,
        .created_at = row.created_at,
    };
}
