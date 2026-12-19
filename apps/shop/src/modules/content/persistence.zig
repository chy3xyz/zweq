//! Parameterized SQL for the content slice (`shop_article`).

const std = @import("std");
const db = @import("../../db.zig");
const model = @import("model.zig");

pub const ListQuery = struct {
    tenant_id: i64,
    account_id: i64 = 0,
    public: bool,
    page: i64,
    page_size: i64,
};

pub const ListResult = struct {
    list: []const model.Article,
    total: i64,
};

fn articleFromRow(allocator: std.mem.Allocator, row: db.Row) !model.Article {
    return .{
        .id = db.intOr(row, 0, 0),
        .account_id = db.intOr(row, 1, 0),
        .title = try db.textDup(allocator, row, 2),
        .content = try db.textDup(allocator, row, 3),
        .status = db.intOr(row, 4, 0),
        .created_at = db.intOr(row, 5, 0),
    };
}

pub fn listArticles(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    q: ListQuery,
) !ListResult {
    var cond: std.ArrayList(u8) = .empty;
    defer cond.deinit(allocator);
    var args: std.ArrayList(db.Value) = .empty;
    defer args.deinit(allocator);

    try cond.appendSlice(allocator, "tenant_id = ?");
    try args.append(allocator, .{ .int = q.tenant_id });
    if (q.account_id > 0) {
        try cond.appendSlice(allocator, " and account_id = ?");
        try args.append(allocator, .{ .int = q.account_id });
    }
    if (q.public) try cond.appendSlice(allocator, " and status = 1");

    const count_sql = try std.fmt.allocPrint(allocator, "select count(*) from shop_article where {s}", .{cond.items});
    defer allocator.free(count_sql);
    var total: i64 = 0;
    {
        var rows = try driver.query(count_sql, args.items);
        defer rows.deinit();
        if (rows.next()) |row| total = db.intOr(row, 0, 0);
        if (rows.nextError()) |err| return err;
    }

    try args.append(allocator, .{ .int = q.page_size });
    try args.append(allocator, .{ .int = @import("../../params.zig").offsetFor(q.page, q.page_size) });

    const list_sql = try std.fmt.allocPrint(
        allocator,
        "select id, account_id, title, content, status, created_at from shop_article where {s}  order by created_at desc, id desc limit ? offset ?",
        .{cond.items},
    );
    defer allocator.free(list_sql);

    var items: std.ArrayList(model.Article) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(list_sql, args.items);
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, try articleFromRow(allocator, row));
    }
    if (rows.nextError()) |err| return err;
    return .{ .list = try items.toOwnedSlice(allocator), .total = total };
}

pub fn getArticle(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
) !?model.Article {
    var rows = try driver.query(
        "select id, account_id, title, content, status, created_at from shop_article where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
    defer rows.deinit();
    const row = rows.next() orelse {
        if (rows.nextError()) |err| return err;
        return null;
    };
    const article = try articleFromRow(allocator, row);
    return article;
}

pub fn createArticle(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    title: []const u8,
    content: []const u8,
    now_sec: i64,
) !i64 {
    const result = try driver.exec(
        "insert into shop_article (tenant_id, account_id, title, content, status, created_at, updated_at) values (?,?,?,?,1,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .string = title },
            .{ .string = content },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}

pub fn deleteArticle(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    _ = try driver.exec(
        "delete from shop_article where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
}

// ── 门店（shop_outlet） ─────────────────────────────────────────────

pub fn listOutlets(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Outlet {
    var sql_buf: std.ArrayList(u8) = .empty;
    defer sql_buf.deinit(allocator);
    var args: std.ArrayList(db.Value) = .empty;
    defer args.deinit(allocator);

    try sql_buf.appendSlice(allocator, "select id, account_id, name, address, mobile, status from shop_outlet where tenant_id = ?");
    try args.append(allocator, .{ .int = tenant_id });
    if (account_id > 0) {
        try sql_buf.appendSlice(allocator, " and account_id = ?");
        try args.append(allocator, .{ .int = account_id });
    }
    // old host used q.All() (no ORDER BY) → sqlite PK asc in practice; pin it.
    try sql_buf.appendSlice(allocator, " order by id asc");

    var items: std.ArrayList(model.Outlet) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(sql_buf.items, args.items);
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, .{
            .id = db.intOr(row, 0, 0),
            .account_id = db.intOr(row, 1, 0),
            .name = try db.textDup(allocator, row, 2),
            .address = try db.textDup(allocator, row, 3),
            .mobile = try db.textDup(allocator, row, 4),
            .status = db.intOr(row, 5, 0),
        });
    }
    if (rows.nextError()) |err| return err;
    return items.toOwnedSlice(allocator);
}

pub fn createOutlet(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    name: []const u8,
    address: []const u8,
    mobile: []const u8,
    now_sec: i64,
) !i64 {
    const result = try driver.exec(
        "insert into shop_outlet (tenant_id, account_id, name, address, mobile, status, created_at, updated_at) values (?,?,?,?,?,1,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .string = name },
            .{ .string = address },
            .{ .string = mobile },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}

/// 旧 host 的 deleteOutlet 只按 id；sidecar 有意带 tenant_id 条件（硬化）。
pub fn deleteOutlet(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    _ = try driver.exec(
        "delete from shop_outlet where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
}

// ── Webhook（shop_webhook） ──────────────────────────────────────────

pub fn listWebhooks(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Webhook {
    var sql_buf: std.ArrayList(u8) = .empty;
    defer sql_buf.deinit(allocator);
    var args: std.ArrayList(db.Value) = .empty;
    defer args.deinit(allocator);

    try sql_buf.appendSlice(allocator, "select id, account_id, url, events, status from shop_webhook where tenant_id = ?");
    try args.append(allocator, .{ .int = tenant_id });
    if (account_id > 0) {
        try sql_buf.appendSlice(allocator, " and account_id = ?");
        try args.append(allocator, .{ .int = account_id });
    }
    try sql_buf.appendSlice(allocator, " and status = 1 order by id asc");

    var items: std.ArrayList(model.Webhook) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(sql_buf.items, args.items);
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, .{
            .id = db.intOr(row, 0, 0),
            .account_id = db.intOr(row, 1, 0),
            .url = try db.textDup(allocator, row, 2),
            .events = try db.textDup(allocator, row, 3),
            .status = db.intOr(row, 4, 0),
        });
    }
    if (rows.nextError()) |err| return err;
    return items.toOwnedSlice(allocator);
}

pub fn createWebhook(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    url: []const u8,
    events: []const u8,
    now_sec: i64,
) !i64 {
    const result = try driver.exec(
        "insert into shop_webhook (tenant_id, account_id, url, events, status, created_at, updated_at) values (?,?,?,?,1,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .string = url },
            .{ .string = events },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}

/// 旧 host 的 deleteWebhook 只按 id；sidecar 有意带 tenant_id 条件（硬化）。
pub fn deleteWebhook(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    _ = try driver.exec(
        "delete from shop_webhook where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
}
