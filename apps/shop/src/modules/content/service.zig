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
