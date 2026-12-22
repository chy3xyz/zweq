//! Persistence over the zent Client — 积分商品 + 兑换记录。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const schema = @import("../../apps_core.zig").schema;
const db_mod = @import("../../apps_core.zig").db;

const graph = zent.codegen.graph.buildGraph(&.{ model.PointsProduct, model.PointsOrder });
pub const infos = graph.types;
/// Shared, application-wide typed client (all schemas registered in schema.zig).
pub const Client = schema.Client;
pub const PointsProductInfo = infos[0];
pub const PointsOrderInfo = infos[1];

pub const PointsProductRow = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    name: []const u8,
    points: i64,
    stock: i64,
    status: i64,
    image: []const u8,
    detail: []const u8,

    pub fn free(self: PointsProductRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.image);
        allocator.free(self.detail);
    }
};

pub const PointsOrderRow = struct {
    id: i64,
    tenant_id: i64,
    account_id: i64,
    openid: []const u8,
    product_id: i64,
    product_name: []const u8,
    points_spent: i64,
    status: []const u8,
    created_at: i64,

    pub fn free(self: PointsOrderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
        allocator.free(self.product_name);
        allocator.free(self.status);
    }
};

pub const ProductListResult = struct {
    items: []PointsProductRow,
    total: i64,

    pub fn free(self: *ProductListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

/// 商品 + 兑换记录存储（同一 Client）。
pub const PointsStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) PointsStore {
        return .{ .allocator = allocator, .client = client };
    }

    fn dupProduct(self: *PointsStore, e: anytype) !PointsProductRow {
        const name = try self.allocator.dupe(u8, e.name);
        errdefer self.allocator.free(name);
        const image = try self.allocator.dupe(u8, e.image);
        errdefer self.allocator.free(image);
        const detail = try self.allocator.dupe(u8, e.detail);
        errdefer self.allocator.free(detail);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .account_id = e.account_id,
            .name = name,
            .points = e.points,
            .stock = e.stock,
            .status = e.status,
            .image = image,
            .detail = detail,
        };
    }

    fn dupOrder(self: *PointsStore, e: anytype) !PointsOrderRow {
        const openid = try self.allocator.dupe(u8, e.openid);
        errdefer self.allocator.free(openid);
        const product_name = try self.allocator.dupe(u8, e.product_name);
        errdefer self.allocator.free(product_name);
        const status = try self.allocator.dupe(u8, e.status);
        errdefer self.allocator.free(status);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .account_id = e.account_id,
            .openid = openid,
            .product_id = e.product_id,
            .product_name = product_name,
            .points_spent = e.points_spent,
            .status = status,
            .created_at = e.created_at orelse 0,
        };
    }

    // ── 商品 ─────────────────────────────────────────────────────

    pub fn createProduct(self: *PointsStore, tenant_id: i64, account_id: i64, name: []const u8, points: i64, stock: i64, status: i64, image: []const u8, detail: []const u8, now: i64) !i64 {
        var b = try self.client.points_product.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", tenant_id);
        _ = try b.setFieldValue("account_id", account_id);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("points", points);
        _ = try b.setFieldValue("stock", stock);
        _ = try b.setFieldValue("image", image);
        _ = try b.setFieldValue("detail", detail);
        // 显式写入，不依赖 DB 默认值（迁移加的列在老库上是 nullable）。
        _ = try b.setFieldValue("status", status);
        _ = try b.setFieldValue("created_at", now);
        _ = try b.setFieldValue("updated_at", now);
        var row = try b.Save();
        defer self.client.points_product.deinitRow(&row);
        return row.id;
    }

    pub fn getProduct(self: *PointsStore, tenant_id: i64, id: i64) !?PointsProductRow {
        const preds = self.client.points_product.predicates;
        var q = self.client.points_product.Query();
        defer q.deinit();
        _ = try q.Where(.{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.idEQ(.{ .int = id }) });
        var entity = (try q.First()) orelse return null;
        defer self.client.points_product.deinitRow(&entity);
        return try self.dupProduct(entity);
    }

    /// `status` 为 -1 表示不过滤；0 下架 / 1 上架（C 端固定传 1）。
    pub fn listProducts(self: *PointsStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, status: i64) !ProductListResult {
        return self.listProductsBudget(page, page_size, tenant_id, account_id, keyword, status, null);
    }

    /// listProducts 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）。
    pub fn listProductsBudget(self: *PointsStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, status: i64, budget_ms: ?i64) !ProductListResult {
        var q = self.client.points_product.Query();
        defer q.deinit();
        db_mod.applyDeadline(&q, budget_ms);
        const preds = self.client.points_product.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        if (keyword.len > 0) _ = try q.Where(.{preds.nameContainsEscaped(keyword)});
        if (status >= 0) _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
        var paged = try q.paged(page, page_size);
        defer paged.deinit();
        var out = try self.allocator.alloc(PointsProductRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupProduct(e);
            n += 1;
        }
        return .{ .items = out, .total = paged.total };
    }

    pub fn updateProduct(self: *PointsStore, id: i64, name: []const u8, points: i64, stock: i64, status: i64, image: []const u8, detail: []const u8, now: i64) !void {
        const preds = self.client.points_product.predicates;
        var upd = self.client.points_product.Update();
        defer upd.deinit();
        _ = try upd.set("name", .{ .string = name });
        _ = try upd.setFieldValue("points", points);
        _ = try upd.setFieldValue("stock", stock);
        _ = try upd.setFieldValue("status", status);
        _ = try upd.set("image", .{ .string = image });
        _ = try upd.set("detail", .{ .string = detail });
        _ = try upd.setFieldValue("updated_at", now);
        _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
        _ = try upd.Save();
    }

    /// 原子减库存（兑换用）：`UPDATE … SET stock=stock-n WHERE tenant AND id AND stock>=n`。
    /// 库存下限校验随 guard 条件进同一条语句，并发兑换不会超卖
    /// （旧实现把 stock 读到 Zig 算出新值再写回绝对值，两个并发请求互相覆盖）。
    /// 返回 true=扣减成功；false=库存不足或商品不存在（affected=0）。
    /// 注意：与 shop.consumeSkuStock 一致，只动 stock 列，不维护 updated_at。
    pub fn decrementStock(self: *PointsStore, tenant_id: i64, id: i64, amount: i64) !bool {
        const preds = self.client.points_product.predicates;
        const affected = try crud.increment(self.client.points_product, "stock", -amount, &.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.idEQ(.{ .int = id }),
            zent.sql.RawArgs("stock >= ?", &.{.{ .int = amount }}),
        });
        return affected > 0;
    }

    /// 回补库存（兑换失败的补偿路径）：stock += n，与 `decrementStock` 互逆。
    pub fn restoreStock(self: *PointsStore, tenant_id: i64, id: i64, amount: i64) !void {
        const preds = self.client.points_product.predicates;
        _ = try crud.increment(self.client.points_product, "stock", amount, &.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.idEQ(.{ .int = id }),
        });
    }

    pub fn deleteProduct(self: *PointsStore, id: i64) !void {
        const preds = self.client.points_product.predicates;
        var d = self.client.points_product.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.idEQ(.{ .int = id })});
        _ = try d.Exec();
    }

    // ── 兑换记录 ─────────────────────────────────────────────────

    pub fn createOrder(self: *PointsStore, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, product_name: []const u8, points_spent: i64, now: i64) !i64 {
        var b = try self.client.points_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", tenant_id);
        _ = try b.setFieldValue("account_id", account_id);
        _ = try b.setFieldValue("openid", openid);
        _ = try b.setFieldValue("product_id", product_id);
        _ = try b.setFieldValue("product_name", product_name);
        _ = try b.setFieldValue("points_spent", points_spent);
        _ = try b.setFieldValue("status", "completed");
        _ = try b.setFieldValue("created_at", now);
        _ = try b.setFieldValue("updated_at", now);
        var row = try b.Save();
        defer self.client.points_order.deinitRow(&row);
        return row.id;
    }

    pub fn listOrders(self: *PointsStore, tenant_id: i64, account_id: i64, openid: ?[]const u8) ![]PointsOrderRow {
        return self.listOrdersBudget(tenant_id, account_id, openid, null);
    }

    /// listOrders 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）。
    pub fn listOrdersBudget(self: *PointsStore, tenant_id: i64, account_id: i64, openid: ?[]const u8, budget_ms: ?i64) ![]PointsOrderRow {
        var q = self.client.points_order.Query();
        defer q.deinit();
        db_mod.applyDeadline(&q, budget_ms);
        const preds = self.client.points_order.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        if (openid) |oid| {
            if (oid.len > 0) _ = try q.Where(.{preds.openidEQ(.{ .string = oid })});
        }
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
        var rows = try q.All();
        defer self.client.points_order.deinitRows(&rows);
        var out = try self.allocator.alloc(PointsOrderRow, rows.items.len);
        errdefer self.allocator.free(out);
        var n: usize = 0;
        errdefer for (out[0..n]) |r| r.free(self.allocator);
        for (rows.items) |e| {
            out[n] = try self.dupOrder(e);
            n += 1;
        }
        return out;
    }
};
