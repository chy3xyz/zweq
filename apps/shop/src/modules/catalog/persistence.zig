//! Parameterized SQL for the catalog slice (shop_category, shop_product,
//! shop_product_sku).

const std = @import("std");
const db = @import("../../db.zig");
const params = @import("../../params.zig");
const model = @import("model.zig");

pub const ProductListQuery = struct {
    tenant_id: i64,
    account_id: i64 = 0,
    category_id: i64 = 0,
    keyword: []const u8 = "",
    public: bool,
    status: i64 = -1,
    page: i64,
    page_size: i64,
};

pub const ProductListResult = struct {
    list: []const model.Product,
    total: i64,
};

fn categoryFromRow(allocator: std.mem.Allocator, row: db.Row) !model.Category {
    return .{
        .id = db.intOr(row, 0, 0),
        .account_id = db.intOr(row, 1, 0),
        .name = try db.textDup(allocator, row, 2),
        .parent_id = db.intOr(row, 3, 0),
        .sort = db.intOr(row, 4, 0),
    };
}

pub fn listCategories(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Category {
    var sql_buf: std.ArrayList(u8) = .empty;
    defer sql_buf.deinit(allocator);
    var args: std.ArrayList(db.Value) = .empty;
    defer args.deinit(allocator);

    try sql_buf.appendSlice(allocator, "select id, account_id, name, parent_id, sort from shop_category where tenant_id = ?");
    try args.append(allocator, .{ .int = tenant_id });
    if (account_id > 0) {
        try sql_buf.appendSlice(allocator, " and account_id = ?");
        try args.append(allocator, .{ .int = account_id });
    }
    try sql_buf.appendSlice(allocator, " order by sort asc, id asc");

    var items: std.ArrayList(model.Category) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(sql_buf.items, args.items);
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, try categoryFromRow(allocator, row));
    }
    if (rows.nextError()) |err| return err;
    return items.toOwnedSlice(allocator);
}

fn productFromRow(allocator: std.mem.Allocator, row: db.Row) !model.Product {
    return .{
        .id = db.intOr(row, 0, 0),
        .account_id = db.intOr(row, 1, 0),
        .category_id = db.intOr(row, 2, 0),
        .name = try db.textDup(allocator, row, 3),
        .image = try db.textDup(allocator, row, 4),
        .images = try db.textDup(allocator, row, 5),
        .content = try db.textDup(allocator, row, 6),
        .price = db.textInt(row, 7),
        .original_price = db.textInt(row, 8),
        .stock = db.intOr(row, 9, 0),
        .sales = db.intOr(row, 10, 0),
        .status = db.intOr(row, 11, 0),
        .created_at = db.intOr(row, 12, 0),
    };
}

pub fn listProducts(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    q: ProductListQuery,
) !ProductListResult {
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
    if (q.category_id > 0) {
        try cond.appendSlice(allocator, " and category_id = ?");
        try args.append(allocator, .{ .int = q.category_id });
    }
    if (q.public) {
        try cond.appendSlice(allocator, " and status = ?");
        try args.append(allocator, .{ .int = 1 });
    } else if (q.status >= 0) {
        try cond.appendSlice(allocator, " and status = ?");
        try args.append(allocator, .{ .int = q.status });
    }
    var keyword_pattern: ?[]u8 = null;
    defer if (keyword_pattern) |pattern| allocator.free(pattern);
    if (q.keyword.len > 0) {
        keyword_pattern = try params.likePattern(allocator, q.keyword);
        try cond.appendSlice(allocator, " and name like ? escape '\\'");
        try args.append(allocator, .{ .string = keyword_pattern.? });
    }

    const count_sql = try std.fmt.allocPrint(allocator, "select count(*) from shop_product where {s}", .{cond.items});
    defer allocator.free(count_sql);
    var total: i64 = 0;
    {
        var rows = try driver.query(count_sql, args.items);
        defer rows.deinit();
        if (rows.next()) |row| total = db.intOr(row, 0, 0);
        if (rows.nextError()) |err| return err;
    }

    try args.append(allocator, .{ .int = q.page_size });
    try args.append(allocator, .{ .int = params.offsetFor(q.page, q.page_size) });

    const list_sql = try std.fmt.allocPrint(
        allocator,
        "select id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at from shop_product where {s} order by created_at desc, id desc limit ? offset ?",
        .{cond.items},
    );
    defer allocator.free(list_sql);

    var items: std.ArrayList(model.Product) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(list_sql, args.items);
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, try productFromRow(allocator, row));
    }
    if (rows.nextError()) |err| return err;
    return .{ .list = try items.toOwnedSlice(allocator), .total = total };
}

pub fn getProduct(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
) !?model.Product {
    var rows = try driver.query(
        "select id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at from shop_product where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
    defer rows.deinit();
    const row = rows.next() orelse {
        if (rows.nextError()) |err| return err;
        return null;
    };
    return try productFromRow(allocator, row);
}

fn skuFromRow(allocator: std.mem.Allocator, row: db.Row) !model.Sku {
    return .{
        .id = db.intOr(row, 0, 0),
        .product_id = db.intOr(row, 1, 0),
        .spec_json = try db.textDup(allocator, row, 2),
        .image = try db.textDup(allocator, row, 3),
        .price = db.textInt(row, 4),
        .stock = db.intOr(row, 5, 0),
    };
}

/// side.py filters skus by product_id only (not tenant_id).
pub fn listSkus(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    product_id: i64,
) ![]const model.Sku {
    var items: std.ArrayList(model.Sku) = .empty;
    errdefer items.deinit(allocator);
    var rows = try driver.query(
        "select id, product_id, spec_json, image, price, stock from shop_product_sku where product_id = ?",
        &.{.{ .int = product_id }},
    );
    defer rows.deinit();
    while (rows.next()) |row| {
        try items.append(allocator, try skuFromRow(allocator, row));
    }
    if (rows.nextError()) |err| return err;
    return items.toOwnedSlice(allocator);
}

pub fn getProductDetail(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
) !?model.ProductDetail {
    const product = (try getProduct(allocator, driver, tenant_id, id)) orelse return null;
    const skus = try listSkus(allocator, driver, id);
    return .{ .product = product, .skus = skus };
}

// ── 管理端写操作（旧 host 的 handler/service/store 语义） ─────────────

pub fn createCategory(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    name: []const u8,
    parent_id: i64,
    sort: i64,
    now_sec: i64,
) !i64 {
    const result = try driver.exec(
        "insert into shop_category (tenant_id, account_id, name, parent_id, sort, created_at, updated_at) values (?,?,?,?,?,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .string = name },
            .{ .int = parent_id },
            .{ .int = sort },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}

/// 旧 host 的 deleteCategory 只按 id 删；sidecar 有意加 tenant_id 条件（硬化）。
pub fn deleteCategory(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    _ = try driver.exec(
        "delete from shop_category where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
}

pub fn createProduct(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    p: model.ProductInput,
    now_sec: i64,
) !i64 {
    var price_buf: [32]u8 = undefined;
    const price = try std.fmt.bufPrint(&price_buf, "{d}", .{p.price});
    var original_buf: [32]u8 = undefined;
    const original_price = try std.fmt.bufPrint(&original_buf, "{d}", .{p.original_price});
    const result = try driver.exec(
        "insert into shop_product (tenant_id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at, updated_at) values (?,?,?,?,?,?,?,?,?,?,0,?,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .int = p.category_id },
            .{ .string = p.name },
            .{ .string = p.image },
            .{ .string = p.images },
            .{ .string = p.content },
            .{ .string = price },
            .{ .string = original_price },
            .{ .int = p.stock },
            .{ .int = p.status },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}

/// 旧 host 只按 id 更新；sidecar 一律带 tenant_id 条件（硬化）。
pub fn updateProduct(
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
    p: model.ProductInput,
    now_sec: i64,
) !bool {
    var price_buf: [32]u8 = undefined;
    const price = try std.fmt.bufPrint(&price_buf, "{d}", .{p.price});
    var original_buf: [32]u8 = undefined;
    const original_price = try std.fmt.bufPrint(&original_buf, "{d}", .{p.original_price});
    const result = try driver.exec(
        "update shop_product set category_id = ?, name = ?, image = ?, images = ?, content = ?, price = ?, original_price = ?, stock = ?, status = ?, updated_at = ? where id = ? and tenant_id = ?",
        &.{
            .{ .int = p.category_id },
            .{ .string = p.name },
            .{ .string = p.image },
            .{ .string = p.images },
            .{ .string = p.content },
            .{ .string = price },
            .{ .string = original_price },
            .{ .int = p.stock },
            .{ .int = p.status },
            .{ .int = now_sec },
            .{ .int = id },
            .{ .int = tenant_id },
        },
    );
    return result.rows_affected > 0;
}

pub fn deleteProduct(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    _ = try driver.exec(
        "delete from shop_product where id = ? and tenant_id = ?",
        &.{ .{ .int = id }, .{ .int = tenant_id } },
    );
}

pub fn deleteSkusByProduct(driver: *db.Sqlite, tenant_id: i64, product_id: i64) !void {
    _ = try driver.exec(
        "delete from shop_product_sku where product_id = ? and tenant_id = ?",
        &.{ .{ .int = product_id }, .{ .int = tenant_id } },
    );
}

pub fn createSku(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    product_id: i64,
    spec_json: []const u8,
    image: []const u8,
    price_value: i64,
    stock: i64,
    now_sec: i64,
) !i64 {
    var price_buf: [32]u8 = undefined;
    const price = try std.fmt.bufPrint(&price_buf, "{d}", .{price_value});
    const result = try driver.exec(
        "insert into shop_product_sku (tenant_id, account_id, product_id, spec_json, image, price, stock, created_at, updated_at) values (?,?,?,?,?,?,?,?,?)",
        &.{
            .{ .int = tenant_id },
            .{ .int = account_id },
            .{ .int = product_id },
            .{ .string = spec_json },
            .{ .string = image },
            .{ .string = price },
            .{ .int = stock },
            .{ .int = now_sec },
            .{ .int = now_sec },
        },
    );
    return result.last_insert_id orelse 0;
}
