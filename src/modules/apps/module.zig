//! ZigModu module `apps` — 热插拔 App（注册表 + 套餐 + 订阅 + sidecar 代理）。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "apps",
    .description = "hot-pluggable apps: registry + plans + subscription + sidecar proxy",
    .dependencies = &.{ "audit", "payment", "setting", "permission", "task", "user", "member" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
