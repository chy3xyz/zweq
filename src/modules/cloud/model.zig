//! cloud 模型聚合出口 —— 3 个 zent schema 的 re-export。
//!
//! 定义按子域拆分在 <domain>/model.zig（license / market）；本文件保持
//! `cloud.model.*` 的引用面（schema.zig 的 cloud_model 引用）不变。

const license_model = @import("license/model.zig");
const market_model = @import("market/model.zig");

// ── license ─────────────────────────────────────────────
pub const License = license_model.License;

// ── market ──────────────────────────────────────────────
pub const MarketPackage = market_model.MarketPackage;
pub const DynamicTable = market_model.DynamicTable;
