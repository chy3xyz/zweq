//! Barrel re-exports for module `app_platform` — 商业平台层。
//! 注册表 / 套餐 / 订阅 / 市场 / 安装包 / 事件总线（HostEvent + outbox）。
pub const model = @import("kernel/model.zig");
pub const builtin = @import("kernel/builtin.zig");
pub const manifest = @import("kernel/manifest.zig");
pub const package = @import("kernel/package.zig");
pub const installer = @import("kernel/installer.zig");
pub const persistence = @import("kernel/persistence.zig");
pub const service = @import("kernel/service.zig");
pub const event_hub = @import("kernel/event_hub.zig");
pub const api_dto = @import("kernel/api_dto.zig");
pub const market_dto = @import("kernel/market_dto.zig");
pub const module = @import("module.zig");
