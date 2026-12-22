//! 内容与门店域模型：门店 / 文章 / webhook 的 zent schema、持久层行类型与 API DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../shop_service.zig");

// ── zent schema ─────────────────────────────────────────

/// 门店（自提点）。status=1 营业。
pub const ShopOutlet = Schema("ShopOutlet", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("name"),
        field.String("address").Default(""),
        field.String("mobile").Default(""),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_outlet_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 文章（内容营销/公告）。status=1 发布。
pub const ShopArticle = Schema("ShopArticle", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("title"),
        field.String("content").Default(""),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_article_tenant_status_at", &.{ "tenant_id", "status", "created_at" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 订单事件 Webhook（支付/发货事件推送商家 URL）。
pub const ShopWebhook = Schema("ShopWebhook", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("url"),
        field.String("events").Default("order.paid"), // 逗号分隔
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_webhook_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

// ── 持久层行类型（Row / ListResult）────────────────────

pub const ShopOutletRow = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    address: []const u8,
    mobile: []const u8,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopOutletRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.address);
        allocator.free(self.mobile);
    }
};

pub const ShopArticleRow = struct {
    id: i64,
    account_id: i64,
    title: []const u8,
    content: []const u8,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopArticleRow, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        allocator.free(self.content);
    }
};

pub const ArticleListResult = struct {
    items: []ShopArticleRow,
    total: i64,

    pub fn free(self: *ArticleListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const ShopWebhookRow = struct {
    id: i64,
    account_id: i64,
    url: []const u8,
    events: []const u8,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopWebhookRow, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        allocator.free(self.events);
    }
};

// ── API DTO 与行 → DTO 映射器 ─────────────────────────

pub const OutletReq = struct {
    account_id: i64,
    name: []const u8,
    address: []const u8 = "",
    mobile: []const u8 = "",
};

pub const OutletDto = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    address: []const u8,
    mobile: []const u8,
    status: i64,
};

pub fn toOutletDto(row: service.ShopOutletRow) OutletDto {
    return .{ .id = row.id, .account_id = row.account_id, .name = row.name, .address = row.address, .mobile = row.mobile, .status = row.status };
}

pub const ArticleReq = struct {
    account_id: i64,
    title: []const u8,
    content: []const u8 = "",
};

pub const ArticleDto = struct {
    id: i64,
    account_id: i64,
    title: []const u8,
    content: []const u8,
    status: i64,
    created_at: i64,
};

pub fn toArticleDto(row: service.ShopArticleRow) ArticleDto {
    return .{ .id = row.id, .account_id = row.account_id, .title = row.title, .content = row.content, .status = row.status, .created_at = row.created_at };
}

pub const AssistantReq = struct {
    account_id: i64,
    openid: []const u8,
    question: []const u8,
};

pub const WebhookReq = struct {
    account_id: i64,
    url: []const u8,
    events: []const u8 = "order.paid",
};

pub const WebhookDto = struct {
    id: i64,
    account_id: i64,
    url: []const u8,
    events: []const u8,
    status: i64,
};

pub fn toWebhookDto(row: service.ShopWebhookRow) WebhookDto {
    return .{ .id = row.id, .account_id = row.account_id, .url = row.url, .events = row.events, .status = row.status };
}

pub const CLoginReq = struct {
    account_id: i64,
    openid: []const u8,
};
