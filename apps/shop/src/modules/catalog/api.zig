//! HTTP API for the catalog slice: categories, products, product detail,
//! admin products. Mounted under `/catalog`.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

const auth = @import("../../auth.zig");
const envelope = @import("../../envelope.zig");
const params = @import("../../params.zig");
const route_meta = @import("../../routes.zig");
const shared_mod = @import("../../state.zig");
const db = @import("../../db.zig");
const model = @import("model.zig");
const service = @import("service.zig");

pub const CatalogApi = struct {
    pub const module_name = "catalog";
    pub const nest = .{"catalog"};
    pub const State = @This();

    shared: *const shared_mod.Shared,

    pub const routes = [_]http.RouteSpec(State){
        .{ .method = .GET, .path = "categories", .handler = categories, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "products", .handler = productsPublic, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "products/{id}", .handler = productDetail, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "admin/products", .handler = productsAdmin, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "categories", .handler = createCategory, .meta = .{ .auth = .public } },
        .{ .method = .DELETE, .path = "categories/{id}", .handler = deleteCategory, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "products", .handler = createProduct, .meta = .{ .auth = .public } },
        .{ .method = .PUT, .path = "products/{id}", .handler = updateProduct, .meta = .{ .auth = .public } },
        .{ .method = .DELETE, .path = "products/{id}", .handler = deleteProduct, .meta = .{ .auth = .public } },
    };

    const ListData = struct {
        list: []const model.Product,
        total: i64,
        page: i64,
        pageSize: i64,
    };

    const Created = struct { id: i64 };

    fn requireAuth(ctx: *http.Context, self: *const State) !bool {
        const now = zmodu.time.wallClockSeconds(self.shared.io);
        if (!auth.verify(self.shared.secret, auth.headersFromContext(ctx), now)) {
            try envelope.fail(ctx, 401, auth.invalid_message);
            return false;
        }
        return true;
    }

    fn failInternal(ctx: *http.Context, err: anyerror) !void {
        const msg = try std.fmt.allocPrint(ctx.allocator, "apps/shop sidecar error: {s}", .{@errorName(err)});
        defer ctx.allocator.free(msg);
        try envelope.fail(ctx, 500, msg);
    }

    fn openDb(ctx: *http.Context, self: *const State) !?db.Sqlite {
        if (self.shared.db_path.len == 0) {
            try envelope.fail(ctx, 503, db.missing_path_message);
            return null;
        }
        return db.open(ctx.allocator, self.shared.db_path) catch |err| {
            try failInternal(ctx, err);
            return null;
        };
    }

    fn categories(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const account_id = params.queryInt(ctx, "account_id", 0);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const list = service.listCategories(ctx.allocator, &holder, tenant, account_id) catch |err|
            return failInternal(ctx, err);
        try envelope.ok(ctx, list);
    }

    fn productsPublic(ctx: *http.Context, self: *State) !void {
        try listProducts(ctx, self, true);
    }

    fn productsAdmin(ctx: *http.Context, self: *State) !void {
        try listProducts(ctx, self, false);
    }

    fn listProducts(ctx: *http.Context, self: *State, public: bool) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const pg = params.pageParams(ctx, 20, if (public) 50 else 100);
        const account_id = params.queryInt(ctx, "account_id", 0);
        const category_id = params.queryInt(ctx, "category_id", 0);
        const keyword = params.trimmedQuery(ctx, "keyword");
        const status = if (public) @as(i64, -1) else params.queryInt(ctx, "status", -1);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const res = service.listProducts(ctx.allocator, &holder, .{
            .tenant_id = tenant,
            .account_id = account_id,
            .category_id = category_id,
            .keyword = keyword,
            .public = public,
            .status = status,
            .page = pg.page,
            .page_size = pg.size,
        }) catch |err| return failInternal(ctx, err);

        try envelope.ok(ctx, ListData{
            .list = res.list,
            .total = res.total,
            .page = pg.page,
            .pageSize = pg.size,
        });
    }

    fn productDetail(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse
            return route_meta.respondUnknown(ctx);
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const detail = service.getProductDetail(ctx.allocator, &holder, tenant, id) catch |err|
            return failInternal(ctx, err);
        const found = detail orelse {
            try envelope.fail(ctx, 404, "商品不存在");
            return;
        };
        try envelope.ok(ctx, found);
    }

    // ── 管理端写操作 ───────────────────────────────────────────────

    fn createCategory(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(CreateCategoryReq, ctx)) orelse return;

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        const created = service.createCategory(&holder, tenant, req.account_id, req.name, req.parent_id, req.sort, now_sec) catch |err|
            return failInternal(ctx, err);
        const new_id = created orelse {
            try envelope.fail(ctx, 400, "InvalidInput");
            return;
        };
        try envelope.ok(ctx, Created{ .id = new_id });
    }

    fn deleteCategory(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse {
            try envelope.fail(ctx, 400, "无效的分类 ID");
            return;
        };
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();
        service.deleteCategory(&holder, tenant, id) catch |err| return failInternal(ctx, err);
        try envelope.okRaw(ctx, "null");
    }

    fn createProduct(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(ProductReq, ctx)) orelse return;

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        const created = service.createProduct(&holder, tenant, req.account_id, toProductInput(req), now_sec) catch |err|
            return failInternal(ctx, err);
        const new_id = created orelse {
            try envelope.fail(ctx, 400, "InvalidInput");
            return;
        };
        try envelope.ok(ctx, Created{ .id = new_id });
    }

    fn updateProduct(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse {
            try envelope.fail(ctx, 400, "无效的商品 ID");
            return;
        };
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(ProductReq, ctx)) orelse return;

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        service.updateProduct(&holder, tenant, req.account_id, id, toProductInput(req), now_sec) catch |err| {
            switch (err) {
                error.InvalidInput => try envelope.fail(ctx, 400, "InvalidInput"),
                error.NotFound => try envelope.fail(ctx, 400, "NotFound"),
                else => try failInternal(ctx, err),
            }
            return;
        };
        try envelope.okRaw(ctx, "null");
    }

    fn deleteProduct(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse {
            try envelope.fail(ctx, 400, "无效的商品 ID");
            return;
        };
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();
        service.deleteProduct(&holder, tenant, id) catch |err| return failInternal(ctx, err);
        try envelope.okRaw(ctx, "null");
    }
};

// ── old host CreateCategoryReq / ProductReq DTOs + strict JSON binding ──

const CreateCategoryReq = struct {
    account_id: i64,
    name: []const u8,
    parent_id: i64 = 0,
    sort: i64 = 0,
};

const SkuReq = model.SkuInput;

const ProductReq = struct {
    account_id: i64,
    category_id: i64 = 0,
    name: []const u8,
    image: []const u8 = "",
    images: []const u8 = "[]",
    content: []const u8 = "",
    price: i64,
    original_price: i64 = 0,
    stock: i64,
    status: i64 = 1,
    skus: []const SkuReq = &.{},
};

fn toProductInput(req: ProductReq) model.ProductInput {
    return .{
        .category_id = req.category_id,
        .name = req.name,
        .image = req.image,
        .images = req.images,
        .content = req.content,
        .price = req.price,
        .original_price = req.original_price,
        .stock = req.stock,
        .status = req.status,
        .skus = req.skus,
    };
}

/// old host ctx.bindJson(T): strict field types, unknown fields ignored,
/// declared defaults honoured; malformed/missing body → 400 请求体格式错误.
fn bindJson(comptime T: type, ctx: *http.Context) !?T {
    const raw = ctx.body orelse "";
    if (raw.len == 0) {
        try envelope.fail(ctx, 400, "请求体格式错误");
        return null;
    }
    const parsed = std.json.parseFromSlice(T, ctx.allocator, raw, .{ .ignore_unknown_fields = true }) catch {
        try envelope.fail(ctx, 400, "请求体格式错误");
        return null;
    };
    return parsed.value;
}
