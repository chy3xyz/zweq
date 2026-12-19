//! Test root for `zig build test`. Importing a file pulls in its test blocks.

const std = @import("std");

test {
    std.testing.refAllDecls(@import("auth.zig"));
    std.testing.refAllDecls(@import("envelope.zig"));
    std.testing.refAllDecls(@import("params.zig"));
    std.testing.refAllDecls(@import("routes.zig"));
    std.testing.refAllDecls(@import("modules/content/persistence.zig"));
    std.testing.refAllDecls(@import("modules/catalog/persistence.zig"));
}
const db = @import("db.zig");
const catalog_persistence = @import("modules/catalog/persistence.zig");
const content_persistence = @import("modules/content/persistence.zig");

const catalog_ddl =
    \\CREATE TABLE shop_category (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, name TEXT NOT NULL, parent_id INTEGER NOT NULL DEFAULT 0, sort INTEGER NOT NULL DEFAULT 0, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()));
    \\CREATE TABLE shop_product (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, category_id INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL, image TEXT NOT NULL DEFAULT '', images TEXT NOT NULL DEFAULT '[]', content TEXT NOT NULL DEFAULT '', price TEXT NOT NULL DEFAULT '0', original_price TEXT NOT NULL DEFAULT '0', stock INTEGER NOT NULL DEFAULT 0, sales INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 1, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()));
    \\CREATE TABLE shop_product_sku (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, product_id INTEGER NOT NULL, spec_json TEXT NOT NULL DEFAULT '[]', image TEXT NOT NULL DEFAULT '', price TEXT NOT NULL DEFAULT '0', stock INTEGER NOT NULL DEFAULT 0, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()));
;

const content_ddl =
    \\CREATE TABLE shop_article (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, title TEXT NOT NULL, content TEXT NOT NULL DEFAULT '', status INTEGER NOT NULL DEFAULT 1, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()));
;

fn execScript(drv: *db.Sqlite, script: []const u8) !void {
    var it = std.mem.splitScalar(u8, script, ';');
    while (it.next()) |stmt| {
        const t = std.mem.trim(u8, stmt, " \n\t\r");
        if (t.len == 0) continue;
        _ = try drv.exec(t, &.{});
    }
}

fn seedCatalog(drv: *db.Sqlite) !void {
    try execScript(drv, catalog_ddl);
    _ = try drv.exec("insert into shop_category (tenant_id, account_id, name, parent_id, sort) values (1,10,'b',0,2), (1,10,'a',0,1)", &.{});
    _ = try drv.exec("insert into shop_product (tenant_id, account_id, category_id, name, image, images, content, price, original_price, stock, sales, status, created_at) values (1,10,1,'Apple 100%','a.png','[]','c','123','150',5,7,1,100), (1,10,1,'Banana','b.png','[]','c','12.50','20',3,2,0,200)", &.{});
    _ = try drv.exec("insert into shop_product_sku (tenant_id, account_id, product_id, spec_json, image, price, stock) values (1,10,1,'[]','r.png','123',2), (1,10,1,'[]','bl.png','130.5',3)", &.{});
}

test "catalog persistence keyword LIKE escaping and filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try seedCatalog(&drv);

    const all = try catalog_persistence.listProducts(a, &drv, .{ .tenant_id = 1, .public = true, .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 1), all.total);
    try std.testing.expectEqualStrings("Apple 100%", all.list[0].name);
    try std.testing.expectEqual(@as(i64, 123), all.list[0].price);

    const kw = try catalog_persistence.listProducts(a, &drv, .{ .tenant_id = 1, .public = true, .keyword = "100%", .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 1), kw.total);
    try std.testing.expectEqualStrings("Apple 100%", kw.list[0].name);

    const kw2 = try catalog_persistence.listProducts(a, &drv, .{ .tenant_id = 1, .public = true, .keyword = "Apple", .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 1), kw2.total);

    const none = try catalog_persistence.listProducts(a, &drv, .{ .tenant_id = 1, .public = true, .keyword = "%", .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 1), none.total); // escaped % matches Apple 100% literally

    const admin = try catalog_persistence.listProducts(a, &drv, .{ .tenant_id = 1, .public = false, .status = 0, .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 1), admin.total);
    try std.testing.expectEqualStrings("Banana", admin.list[0].name);

    const cats = try catalog_persistence.listCategories(a, &drv, 1, 0);
    try std.testing.expectEqual(@as(usize, 2), cats.len);
    try std.testing.expectEqualStrings("a", cats[0].name);

    const detail = (try catalog_persistence.getProductDetail(a, &drv, 1, 1)).?;
    try std.testing.expectEqual(@as(usize, 2), detail.skus.len);
    try std.testing.expectEqual(@as(i64, 0), detail.skus[1].price);
}

test "content persistence create/list/detail/delete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try execScript(&drv, content_ddl);

    const id = try content_persistence.createArticle(&drv, 1, 10, "hello", "world", 500);
    try std.testing.expectEqual(@as(i64, 1), id);
    const art = (try content_persistence.getArticle(a, &drv, 1, id)).?;
    try std.testing.expectEqualStrings("hello", art.title);
    try std.testing.expectEqual(@as(i64, 500), art.created_at);

    _ = try content_persistence.createArticle(&drv, 1, 10, "second", "x", 600);
    const listed = try content_persistence.listArticles(a, &drv, .{ .tenant_id = 1, .public = true, .page = 1, .page_size = 20 });
    try std.testing.expectEqual(@as(i64, 2), listed.total);
    try std.testing.expectEqualStrings("second", listed.list[0].title);

    try content_persistence.deleteArticle(&drv, 1, id);
    try std.testing.expect((try content_persistence.getArticle(a, &drv, 1, id)) == null);
}
