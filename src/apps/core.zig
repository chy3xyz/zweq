//! App → core 引用门面（`src/apps/core.zig`）。
//!
//! 10 个 builtin App 模块住在 `src/apps/<slug>/`，只通过这个门面引用 core：
//!
//! ```zig
//! const user_svc = @import("../core.zig").user.service;
//! const mw = @import("../core.zig").middleware.auth;
//! const db = @import("../core.zig").db;
//! ```
//!
//! 规则：
//!   - App → core：`@import("<rel>/core.zig").<namespace>`（源码里不再出现 `../modules/<name>/…`）；
//!   - App → 兄弟 App：相对路径照旧（如 `../coupon/service.zig`）；
//!   - 门面只收 core 侧（模块根 + db/schema + middleware/http/services 小件），
//!     App 之间的依赖（coupon / member_card / distribution）不进门面。
//!
//! `scripts/check_module_deps.py` 会把 `@import("…core.zig").<namespace>` 解析成
//! 对 `<namespace>` 模块的依赖（namespace → module 的映射来自下面这些模块根声明）。

// Core module roots used by apps.
pub const account = @import("../modules/account/root.zig");
pub const audit = @import("../modules/audit/root.zig");
pub const member = @import("../modules/member/root.zig");
pub const message = @import("../modules/message/root.zig");
pub const module = @import("../modules/module/root.zig");
pub const payment = @import("../modules/payment/root.zig");
pub const setting = @import("../modules/setting/root.zig");
pub const task = @import("../modules/task/root.zig");
pub const user = @import("../modules/user/root.zig");

// Non-module core pieces used by apps.
pub const db = @import("../db.zig");
pub const schema = @import("../schema.zig");

pub const middleware = struct {
    pub const auth = @import("../middleware/auth.zig");
    pub const rate_limit = @import("../middleware/rate_limit.zig");
    pub const db_error = @import("../middleware/db_error.zig");
};

pub const http = struct {
    pub const url_guard = @import("../http/url_guard.zig");
};

pub const services = struct {
    pub const wechat_log = @import("../services/wechat_log.zig");
};
