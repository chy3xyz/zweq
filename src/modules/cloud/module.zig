//! ZigModu module `cloud` — site licenses + marketplace.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "cloud",
    .description = "site licenses (授权码) and module marketplace",
    .dependencies = &.{ "audit", "module", "user" },
    .allowed_dependencies = &.{ "audit", "module", "user" },
    .is_internal = false,
    // 子域（zmodu 0.43.21）：按能力拆 license（授权码）/ market（应用市场 + manifest 动态表）。
    // 共享内核在 composition root（src/cloud_service.zig / src/cloud_persistence.zig）；
    // 子域之间无 import（allowed 为空），组合层（module 根 api/model/service/persistence）只走 public。
    .domains = &.{
        .{
            .name = "license",
            .path = "license",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{"License"},
        },
        .{
            .name = "market",
            .path = "market",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .owns = &.{ "MarketPackage", "DynamicTable" },
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
