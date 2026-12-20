//! Barrel re-exports for module `app_platform` — 商业平台层。
//! 注册表 / 套餐 / 订阅 / 市场 / 安装包 / 事件总线（HostEvent + outbox）。
pub const model = @import("model.zig");
pub const builtin = @import("builtin.zig");
pub const manifest = @import("manifest.zig");
pub const package = @import("package.zig");
pub const installer = @import("installer.zig");
pub const persistence = @import("persistence.zig");
pub const service = @import("service.zig");
pub const event_hub = @import("event_hub.zig");
pub const api_dto = @import("api_dto.zig");
pub const market_dto = @import("market_dto.zig");
pub const module = @import("module.zig");
