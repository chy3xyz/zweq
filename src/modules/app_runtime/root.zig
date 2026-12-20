//! Barrel re-exports for module `app_runtime` — sidecar 运行时层。
//! 进程托管（supervisor）/ G2 bridge / outbox API / runtime API 与复合路由宿主。
pub const api = @import("api.zig");
pub const api_runtime = @import("api_runtime.zig");
pub const bridge = @import("bridge.zig");
pub const bridge_contract = @import("bridge_contract.zig");
pub const supervisor = @import("supervisor.zig");
pub const outbox_api = @import("outbox_api.zig");
pub const module = @import("module.zig");
