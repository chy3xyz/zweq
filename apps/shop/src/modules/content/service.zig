//! Business layer for the content slice: validation + orchestration over the
//! persistence helpers. No HTTP types here.

const std = @import("std");
const db = @import("../../db.zig");
const persistence = @import("persistence.zig");
const model = @import("model.zig");

pub const ListQuery = persistence.ListQuery;
pub const ListResult = persistence.ListResult;

pub const whitespace = " \t\n\r\x0b\x0c";

pub fn listArticles(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    q: ListQuery,
) !ListResult {
    return persistence.listArticles(allocator, driver, q);
}

pub fn getArticle(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
) !?model.Article {
    return persistence.getArticle(allocator, driver, tenant_id, id);
}

/// side.py: title = str(body.title or "").strip(); empty -> 400.
/// Returns null when the trimmed title is empty.
pub fn createArticle(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    title_raw: []const u8,
    content: []const u8,
    now_sec: i64,
) !?i64 {
    const title = std.mem.trim(u8, title_raw, whitespace);
    if (title.len == 0) return null;
    return try persistence.createArticle(driver, tenant_id, account_id, title, content, now_sec);
}

pub fn deleteArticle(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    return persistence.deleteArticle(driver, tenant_id, id);
}

// ── 门店 ────────────────────────────────────────────────────────────

pub fn createOutlet(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    name: []const u8,
    address: []const u8,
    mobile: []const u8,
    now_sec: i64,
) !?i64 {
    if (std.mem.trim(u8, name, " \t").len == 0) return null;
    return try persistence.createOutlet(driver, tenant_id, account_id, name, address, mobile, now_sec);
}

pub fn listOutlets(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Outlet {
    return persistence.listOutlets(allocator, driver, tenant_id, account_id);
}

pub fn deleteOutlet(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    return persistence.deleteOutlet(driver, tenant_id, id);
}

// ── Webhook ─────────────────────────────────────────────────────────

/// old service.createWebhook: trim(url) non-empty AND contains "http".
pub fn validWebhookUrl(url: []const u8) bool {
    return std.mem.trim(u8, url, " \t").len > 0 and std.mem.indexOf(u8, url, "http") != null;
}

pub fn createWebhook(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    url: []const u8,
    events: []const u8,
    now_sec: i64,
) !?i64 {
    if (!validWebhookUrl(url)) return null;
    return try persistence.createWebhook(driver, tenant_id, account_id, url, events, now_sec);
}

pub fn listWebhooks(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Webhook {
    return persistence.listWebhooks(allocator, driver, tenant_id, account_id);
}

pub fn deleteWebhook(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    return persistence.deleteWebhook(driver, tenant_id, id);
}

// ── AI 助手（旧 content.zig assistant 的关键词规则逐字搬） ──────────

/// 智能客服：关键词规则解析订单上下文（不依赖 LLM）；返回引导文本。
/// 关键词顺序 / 过滤条件 / 文案 / 金额小数格式化都与旧 host 的
/// `ShopService.assistant` 一致（含旧 bug：支付统计不过滤 openid）。
pub fn assistant(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    openid: []const u8,
    question: []const u8,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    const q = std.mem.trim(u8, question, " \t\n");

    // 订单状态
    if (std.mem.indexOf(u8, q, "订单") != null or std.mem.indexOf(u8, q, "order") != null) {
        const orders = try persistence.assistantListOrders(allocator, driver, tenant_id, account_id, openid, -1, 3);
        if (orders.len == 0) {
            try buf.appendSlice(allocator, "您还没有订单，快去商城逛逛吧～");
        } else {
            try buf.appendSlice(allocator, "最近订单：\n");
            for (orders) |o| {
                try buf.appendSlice(allocator, o.order_no);
                try buf.appendSlice(allocator, " · ");
                try buf.appendSlice(allocator, switch (o.status) {
                    0 => "待支付",
                    1 => "已支付",
                    2 => "已发货",
                    3 => "已完成",
                    else => "已取消",
                });
                try buf.appendSlice(allocator, " · ");
                const pay = std.fmt.parseInt(i64, o.pay_amount, 10) catch 0;
                const fen = @mod(pay, 100);
                if (fen < 10) {
                    try buf.print(allocator, "{d}.0{d} 元\n", .{ @divTrunc(pay, 100), fen });
                } else {
                    try buf.print(allocator, "{d}.{d} 元\n", .{ @divTrunc(pay, 100), fen });
                }
            }
        }
        return buf.toOwnedSlice(allocator);
    }

    // 物流
    if (std.mem.indexOf(u8, q, "物流") != null or std.mem.indexOf(u8, q, "快递") != null) {
        const orders = try persistence.assistantListOrders(allocator, driver, tenant_id, account_id, openid, 2, 1);
        if (orders.len == 0) {
            try buf.appendSlice(allocator, "您没有已发货的订单");
        } else {
            const o = orders[0];
            try buf.appendSlice(allocator, "最新物流：");
            try buf.appendSlice(allocator, o.express_company);
            try buf.appendSlice(allocator, " 单号 ");
            try buf.appendSlice(allocator, o.express_no);
        }
        return buf.toOwnedSlice(allocator);
    }

    // 待支付（旧 countOrdersByStatus 不带 openid）
    if (std.mem.indexOf(u8, q, "支付") != null or std.mem.indexOf(u8, q, "付款") != null) {
        const pending = persistence.countOrdersByStatus(driver, tenant_id, account_id, 0) catch 0;
        const paid = persistence.countOrdersByStatus(driver, tenant_id, account_id, 1) catch 0;
        try buf.print(allocator, "待支付 {d} 单，已支付 {d} 单", .{ pending, paid });
        return buf.toOwnedSlice(allocator);
    }

    // 收藏（tenant + openid，无 account_id）
    if (std.mem.indexOf(u8, q, "收藏") != null) {
        const n = persistence.countFavorites(driver, tenant_id, openid) catch 0;
        try buf.print(allocator, "您收藏了 {d} 件商品", .{n});
        return buf.toOwnedSlice(allocator);
    }

    // 默认引导
    try buf.appendSlice(allocator, "我可以帮您查询订单、物流、支付状态和收藏。试试问我「我的订单」「物流到哪了」");
    return buf.toOwnedSlice(allocator);
}
