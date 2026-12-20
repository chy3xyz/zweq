//! App 持久层行类型 / 输入 DTO：从 persistence.zig 原样搬出。

const std = @import("std");

pub const AppRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    base_url: []const u8,
    secret: []const u8,
    status: []const u8,
    trial_days: i64,
    manifest: []const u8,
    install_state: []const u8,
    install_error: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.description);
        allocator.free(self.base_url);
        allocator.free(self.secret);
        allocator.free(self.status);
        allocator.free(self.manifest);
        allocator.free(self.install_state);
        allocator.free(self.install_error);
    }
};

pub const AppPlanRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    code: []const u8,
    title: []const u8,
    price_cents: i64,
    days: i64,
    modules: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppPlanRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.code);
        allocator.free(self.title);
        allocator.free(self.modules);
    }
};

pub const AppSubscriptionRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    status: []const u8,
    started_at: i64,
    expires_at: i64,
    trial: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppSubscriptionRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.status);
    }
};

pub const AppReceiptRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    amount_cents: i64,
    days: i64,
    note: []const u8,
    created_at: i64,

    pub fn free(self: AppReceiptRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.note);
    }
};

pub const AppConfigRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    config_key: []const u8,
    config_value: []const u8,
    updated_at: i64,

    pub fn free(self: AppConfigRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.config_key);
        allocator.free(self.config_value);
    }
};

pub const AppOrderRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    order_no: []const u8,
    amount_cents: i64,
    days: i64,
    status: []const u8,
    openid: []const u8,
    paid_at: i64,
    expires_at: i64,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppOrderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.order_no);
        allocator.free(self.status);
        allocator.free(self.openid);
    }
};

pub const MarketItemRow = struct {
    id: i64,
    slug: []const u8,
    name: []const u8,
    summary: []const u8,
    description: []const u8,
    category: []const u8,
    author: []const u8,
    version: []const u8,
    icon: []const u8,
    homepage: []const u8,
    price_cents: i64,
    installs: i64,
    rating_sum: i64,
    rating_count: i64,
    published: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: MarketItemRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.summary);
        allocator.free(self.description);
        allocator.free(self.category);
        allocator.free(self.author);
        allocator.free(self.version);
        allocator.free(self.icon);
        allocator.free(self.homepage);
    }
};

pub const MarketRatingRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    stars: i64,
    comment: []const u8,
    reply: []const u8,
    reply_at: i64,
    hidden: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: MarketRatingRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.comment);
        allocator.free(self.reply);
    }
};

pub const MarketItemInput = struct {
    slug: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    description: []const u8 = "",
    category: []const u8 = "general",
    author: []const u8 = "",
    version: []const u8 = "1.0.0",
    icon: []const u8 = "",
    homepage: []const u8 = "",
    price_cents: i64 = 0,
    published: bool = true,
};

pub const AppPage = struct {
    items: []AppRow,
    total: usize,
};

pub const IdempotencyRow = struct {
    id: i64,
    result_json: []const u8,
    created_at: i64,

    pub fn free(self: IdempotencyRow, allocator: std.mem.Allocator) void {
        allocator.free(self.result_json);
    }
};
