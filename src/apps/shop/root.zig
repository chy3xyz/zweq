//! Barrel re-exports for module `shop`.
pub const model = @import("model.zig");
pub const persistence = @import("../../shop_persistence.zig");
pub const service = @import("../../shop_service.zig");
pub const api = @import("api.zig");
pub const module = @import("module.zig");

// 按域 model 入口（schema + 行类型 + DTO）。
pub const catalog = @import("catalog/model.zig");
pub const trade = @import("trade/model.zig");
pub const marketing = @import("marketing/model.zig");
pub const content = @import("content/model.zig");
