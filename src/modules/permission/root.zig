//! Barrel re-exports for module `permission`.
pub const model = @import("rbac/model.zig");
pub const persistence = @import("rbac/persistence.zig");
pub const service = @import("rbac/service.zig");
pub const api = @import("rbac/api.zig");
pub const module = @import("module.zig");
pub const seed = @import("seed/service.zig");
