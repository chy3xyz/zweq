//! Module descriptor for the content slice + the route table type export.

const zmodu = @import("zmodu");
const api = @import("api.zig");

pub const ContentApi = api.ContentApi;

pub const ContentModule = struct {
    pub const info = zmodu.api.Module{
        .name = "content",
        .description = "shop content: articles (public list/detail, admin list/create/delete)",
        .dependencies = &.{},
    };

    pub fn init() !void {}
    pub fn deinit() void {}
};
