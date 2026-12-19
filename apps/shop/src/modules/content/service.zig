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
