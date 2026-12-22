//! App 市场 DTO / 请求体（从 api.zig 拆出：api.zig 超 1800 行大小门禁）。

pub const MarketItemDto = struct {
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
    rating: f64,
    installed: bool = false,
    published: bool = true,
    created_at: i64,
    updated_at: i64,
};

pub const MarketRatingDto = struct {
    id: i64,
    stars: i64,
    comment: []const u8,
    reply: []const u8,
    reply_at: i64,
    hidden: bool,
    created_at: i64,
};

pub fn marketItemDto(r: anytype) MarketItemDto {
    return .{
        .slug = r.slug,
        .name = r.name,
        .summary = r.summary,
        .description = r.description,
        .category = r.category,
        .author = r.author,
        .version = r.version,
        .icon = r.icon,
        .homepage = r.homepage,
        .price_cents = r.price_cents,
        .installs = r.installs,
        .rating_sum = r.rating_sum,
        .rating_count = r.rating_count,
        .rating = if (r.rating_count > 0)
            @as(f64, @floatFromInt(r.rating_sum)) / @as(f64, @floatFromInt(r.rating_count))
        else
            0,
        .published = r.published,
        .created_at = r.created_at,
        .updated_at = r.updated_at,
    };
}

pub const MarketPublishReq = struct {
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
pub const MarketRateReq = struct {
    stars: i64 = 5,
    comment: []const u8 = "",
};
pub const MarketStatusReq = struct { published: bool = true };
pub const MarketReplyReq = struct { reply: []const u8 = "" };
pub const MarketHiddenReq = struct { hidden: bool = true };
