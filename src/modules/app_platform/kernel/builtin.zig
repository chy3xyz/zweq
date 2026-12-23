//! Thin forwarder: builtin App 注册表已搬到 `src/apps_registry.zig`（描述符在 `src/apps/<slug>/app.zig`）。
//!
//! 保留 `apps.builtin.*` 这个旧引用面（service.zig / app_subscription.zig / nav/admin.zig /
//! middleware/metrics.zig / tests）—— 只做再导出，没有任何逻辑。

const registry = @import("../../../apps_registry.zig");

pub const BuiltinApp = @import("../../../apps/types.zig").BuiltinApp;
pub const BuiltinModule = @import("../../../apps/types.zig").BuiltinModule;

pub const all = registry.all;
pub const bySlug = registry.bySlug;
pub const byHostModule = registry.byHostModule;
