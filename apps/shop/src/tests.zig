//! Test root for `zig build test`. Importing a file pulls in its test blocks.

const std = @import("std");

test {
    std.testing.refAllDecls(@import("auth.zig"));
    std.testing.refAllDecls(@import("envelope.zig"));
    std.testing.refAllDecls(@import("params.zig"));
    std.testing.refAllDecls(@import("routes.zig"));
    std.testing.refAllDecls(@import("url_guard.zig"));
    std.testing.refAllDecls(@import("host_bridge.zig"));
    std.testing.refAllDecls(@import("modules/content/persistence.zig"));
    std.testing.refAllDecls(@import("modules/catalog/persistence.zig"));
}
const db = @import("db.zig");
const catalog_persistence = @import("modules/catalog/persistence.zig");
const content_persistence = @import("modules/content/persistence.zig");
const catalog_service = @import("modules/catalog/service.zig");
const content_service = @import("modules/content/service.zig");
const catalog_model = @import("modules/catalog/model.zig");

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

test "validation helpers: category/product name, price, stock and webhook url" {
    try std.testing.expect(catalog_service.validName("x"));
    try std.testing.expect(!catalog_service.validName(""));
    try std.testing.expect(!catalog_service.validName(" \t "));
    try std.testing.expect(catalog_service.validProduct(.{ .name = "x", .price = 0, .stock = 0 }));
    try std.testing.expect(!catalog_service.validProduct(.{ .name = " ", .price = 1, .stock = 1 }));
    try std.testing.expect(!catalog_service.validProduct(.{ .name = "x", .price = -1, .stock = 1 }));
    try std.testing.expect(!catalog_service.validProduct(.{ .name = "x", .price = 1, .stock = -1 }));
    try std.testing.expect(content_service.validWebhookUrl("https://example.com/hook"));
    try std.testing.expect(!content_service.validWebhookUrl(""));
    try std.testing.expect(!content_service.validWebhookUrl("   "));
    try std.testing.expect(!content_service.validWebhookUrl("ftp://example.com/hook"));
}

test "catalog write service: category CRUD + product default SKU + update rebuild + tenant scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try seedCatalog(&drv);

    const cid = (try catalog_service.createCategory(&drv, 1, 10, "新分类", 0, 7, 1000)).?;
    try std.testing.expect(cid > 2);
    try std.testing.expect((try catalog_service.createCategory(&drv, 1, 10, " ", 0, 0, 1000)) == null);
    try catalog_service.deleteCategory(&drv, 2, cid);
    var cats = try catalog_service.listCategories(a, &drv, 1, 10);
    try std.testing.expectEqual(@as(usize, 3), cats.len);
    try catalog_service.deleteCategory(&drv, 1, cid);
    cats = try catalog_service.listCategories(a, &drv, 1, 10);
    try std.testing.expectEqual(@as(usize, 2), cats.len);

    const pid = (try catalog_service.createProduct(&drv, 1, 10, .{ .name = "新商品", .price = 77, .stock = 4 }, 1000)).?;
    const detail = (try catalog_persistence.getProductDetail(a, &drv, 1, pid)).?;
    try std.testing.expectEqual(@as(usize, 1), detail.skus.len);
    try std.testing.expectEqualStrings("[]", detail.skus[0].spec_json);
    try std.testing.expectEqual(@as(i64, 77), detail.skus[0].price);
    try std.testing.expectEqual(@as(i64, 4), detail.skus[0].stock);
    try std.testing.expect((try catalog_service.createProduct(&drv, 1, 10, .{ .name = "", .price = 1, .stock = 1 }, 1000)) == null);

    try catalog_service.updateProduct(&drv, 1, 10, pid, .{
        .name = "改名商品",
        .price = 88,
        .stock = 5,
        .skus = &.{.{ .spec_json = "[1]", .image = "i.png", .price = 66, .stock = 1 }},
    }, 2000);
    const detail2 = (try catalog_persistence.getProductDetail(a, &drv, 1, pid)).?;
    try std.testing.expectEqualStrings("改名商品", detail2.product.name);
    try std.testing.expectEqual(@as(i64, 88), detail2.product.price);
    try std.testing.expectEqual(@as(usize, 1), detail2.skus.len);
    try std.testing.expectEqual(@as(i64, 66), detail2.skus[0].price);
    try std.testing.expectError(error.NotFound, catalog_service.updateProduct(&drv, 2, 10, pid, .{ .name = "x", .price = 1, .stock = 1 }, 2000));

    try catalog_service.deleteProduct(&drv, 2, pid);
    try std.testing.expect((try catalog_persistence.getProductDetail(a, &drv, 1, pid)) != null);
    try catalog_service.deleteProduct(&drv, 1, pid);
    try std.testing.expect((try catalog_persistence.getProductDetail(a, &drv, 1, pid)) == null);
}

test "content outlet and webhook persistence: filters, order, tenant scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try execScript(&drv, content_ddl);
    _ = try drv.exec("CREATE TABLE shop_outlet (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, name TEXT NOT NULL, address TEXT NOT NULL DEFAULT '', mobile TEXT NOT NULL DEFAULT '', status INTEGER NOT NULL DEFAULT 1, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()))", &.{});
    _ = try drv.exec("CREATE TABLE shop_webhook (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, url TEXT NOT NULL, events TEXT NOT NULL DEFAULT 'order.paid', status INTEGER NOT NULL DEFAULT 1, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()))", &.{});

    const oid = try content_persistence.createOutlet(&drv, 1, 10, "门店一", "地址", "13800000000", 100);
    _ = try content_persistence.createOutlet(&drv, 1, 20, "门店二", "", "", 100);
    const outlets = try content_persistence.listOutlets(a, &drv, 1, 0);
    try std.testing.expectEqual(@as(usize, 2), outlets.len);
    try std.testing.expectEqualStrings("门店一", outlets[0].name);
    try std.testing.expectEqual(@as(i64, 1), outlets[0].status);
    try std.testing.expectEqual(@as(usize, 1), (try content_persistence.listOutlets(a, &drv, 1, 20)).len);
    try std.testing.expectEqual(@as(usize, 0), (try content_persistence.listOutlets(a, &drv, 2, 0)).len);
    try content_persistence.deleteOutlet(&drv, 2, oid);
    try std.testing.expectEqual(@as(usize, 2), (try content_persistence.listOutlets(a, &drv, 1, 0)).len);
    try content_persistence.deleteOutlet(&drv, 1, oid);
    try std.testing.expectEqual(@as(usize, 1), (try content_persistence.listOutlets(a, &drv, 1, 0)).len);

    const wid = try content_persistence.createWebhook(&drv, 1, 10, "https://hook.example/a", "order.paid", 100);
    _ = try content_persistence.createWebhook(&drv, 1, 10, "https://hook.example/b", "order.paid", 100);
    _ = try drv.exec("update shop_webhook set status = 0 where url = 'https://hook.example/b'", &.{});
    const hooks = try content_persistence.listWebhooks(a, &drv, 1, 0);
    try std.testing.expectEqual(@as(usize, 1), hooks.len);
    try std.testing.expectEqualStrings("https://hook.example/a", hooks[0].url);
    try std.testing.expectEqual(@as(usize, 0), (try content_persistence.listWebhooks(a, &drv, 2, 0)).len);
    try content_persistence.deleteWebhook(&drv, 2, wid);
    try std.testing.expectEqual(@as(usize, 1), (try content_persistence.listWebhooks(a, &drv, 1, 0)).len);
    try content_persistence.deleteWebhook(&drv, 1, wid);
    try std.testing.expectEqual(@as(usize, 0), (try content_persistence.listWebhooks(a, &drv, 1, 0)).len);
}

const assistant_ddl =
    \\CREATE TABLE shop_order (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, order_no TEXT NOT NULL, openid TEXT NOT NULL, pay_amount TEXT NOT NULL DEFAULT '0', status INTEGER NOT NULL DEFAULT 0, express_company TEXT NOT NULL DEFAULT '', express_no TEXT NOT NULL DEFAULT '', created_at BIGINT DEFAULT (unixepoch()));
    \\CREATE TABLE shop_favorite (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL DEFAULT 1, account_id INTEGER NOT NULL, openid TEXT NOT NULL, product_id INTEGER NOT NULL, created_at BIGINT DEFAULT (unixepoch()), updated_at BIGINT DEFAULT (unixepoch()));
;

fn seedAssistant(drv: *db.Sqlite) !void {
    try execScript(drv, assistant_ddl);
    _ = try drv.exec(
        "insert into shop_order (tenant_id, account_id, order_no, openid, pay_amount, status, express_company, express_no, created_at) values " ++
            "(1,10,'A100','o1','1234',0,'','',100)," ++
            "(1,10,'A200','o1','105',1,'','',200)," ++
            "(1,10,'A300','o1','5',2,'顺丰','SF123',300)," ++
            "(1,10,'A400','o1','0',3,'','',400)," ++
            "(1,10,'A500','o1','9999',4,'','',500)," ++
            "(1,10,'B100','o2','999',1,'','',600)," ++
            "(1,10,'B200','o2','777',0,'','',650)," ++
            "(1,10,'A050','o1','1',2,'旧物流','OLD',50)," ++
            "(2,10,'T200','o1','5000',0,'','',700)",
        &.{},
    );
    _ = try drv.exec(
        "insert into shop_favorite (tenant_id, account_id, openid, product_id) values " ++
            "(1,20,'o1',1),(1,20,'o1',2),(1,20,'o1',3),(1,20,'o2',4),(2,20,'o1',5)",
        &.{},
    );
}

test "content assistant: keyword dispatch, filters, order formatting and counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try seedAssistant(&drv);

    const orders = try content_service.assistant(a, &drv, 1, 10, "o1", "我的订单");
    try std.testing.expectEqualStrings(
        "最近订单：\nA500 · 已取消 · 99.99 元\nA400 · 已完成 · 0.00 元\nA300 · 已发货 · 0.05 元\n",
        orders,
    );
    // trim(question) + 英文 order 关键字也走订单分支。
    const orders2 = try content_service.assistant(a, &drv, 1, 10, "o1", "  my order \t\n");
    try std.testing.expectEqualStrings(orders, orders2);

    const logistics = try content_service.assistant(a, &drv, 1, 10, "o1", "物流到哪了");
    try std.testing.expectEqualStrings("最新物流：顺丰 单号 SF123", logistics);
    const express = try content_service.assistant(a, &drv, 1, 10, "o1", "快递");
    try std.testing.expectEqualStrings(logistics, express);

    // 支付统计照旧只按 tenant + account_id（没有 openid 过滤）：o2 的两单也算进去。
    const pay = try content_service.assistant(a, &drv, 1, 10, "o1", "支付状态");
    try std.testing.expectEqualStrings("待支付 2 单，已支付 2 单", pay);
    const pay2 = try content_service.assistant(a, &drv, 1, 10, "o1", "怎么付款");
    try std.testing.expectEqualStrings(pay, pay2);

    // 收藏按 tenant + openid（无 account_id）→ o1 的 3 条。
    const fav = try content_service.assistant(a, &drv, 1, 10, "o1", "我的收藏");
    try std.testing.expectEqualStrings("您收藏了 3 件商品", fav);

    const fallback = try content_service.assistant(a, &drv, 1, 10, "o1", "你好");
    try std.testing.expectEqualStrings("我可以帮您查询订单、物流、支付状态和收藏。试试问我「我的订单」「物流到哪了」", fallback);

    // 空结果文案 + tenant 隔离。
    const empty_orders = try content_service.assistant(a, &drv, 9, 10, "o1", "订单");
    try std.testing.expectEqualStrings("您还没有订单，快去商城逛逛吧～", empty_orders);
    const no_shipping = try content_service.assistant(a, &drv, 9, 10, "o1", "物流");
    try std.testing.expectEqualStrings("您没有已发货的订单", no_shipping);
    const empty_fav = try content_service.assistant(a, &drv, 9, 10, "o1", "收藏");
    try std.testing.expectEqualStrings("您收藏了 0 件商品", empty_fav);
    const empty_pay = try content_service.assistant(a, &drv, 9, 10, "o1", "支付");
    try std.testing.expectEqualStrings("待支付 0 单，已支付 0 单", empty_pay);
}

test "content assistant: malformed pay_amount falls back to 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var drv = try db.open(a, ":memory:");
    defer drv.close();
    try execScript(&drv, assistant_ddl);
    _ = try drv.exec(
        "insert into shop_order (tenant_id, account_id, order_no, openid, pay_amount, status, created_at) values " ++
            "(1,10,'X1','o1','not-a-number',1,100),(1,10,'X2','o1','1050',1,101),(1,10,'X3','o1','110',1,102)",
        &.{},
    );
    const reply = try content_service.assistant(a, &drv, 1, 10, "o1", "订单");
    try std.testing.expectEqualStrings(
        "最近订单：\nX3 · 已支付 · 1.10 元\nX2 · 已支付 · 10.50 元\nX1 · 已支付 · 0.00 元\n",
        reply,
    );
}
