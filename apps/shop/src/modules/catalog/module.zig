//! Module descriptor for the catalog slice + the route table type export.

const zmodu = @import("zmodu");
const api = @import("api.zig");

pub const CatalogApi = api.CatalogApi;

pub const CatalogModule = struct {
    pub const info = zmodu.api.Module{
        .name = "catalog",
        .description = "shop catalog: categories, products, product detail, admin products",
        .dependencies = &.{},
    };

    pub fn init() !void {}
    pub fn deinit() void {}
};
