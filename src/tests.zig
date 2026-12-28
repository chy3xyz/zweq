//! Unit tests for zweq. DB-backed tests use an in-memory zent store;
//! HTTP-layer tests dispatch through zigmodu's Testkit without a socket.
//! Tenant tests cover default bootstrap, JWT aud binding and row isolation.
//!
//! 测试按域拆分在 src/tests/ 下；本文件只是聚合入口（Zig 会收集
//! 从这里可达的所有 test 块）。共享夹具见 tests/common.zig。

test {
    _ = @import("tests/core_test.zig");
    _ = @import("tests/user_test.zig");
    _ = @import("tests/platform_test.zig");
    _ = @import("tests/ai_test.zig");
    _ = @import("tests/wechat_test.zig");
    _ = @import("tests/permission_cache_test.zig");
    _ = @import("tests/user_cache_test.zig");
    _ = @import("tests/marketing_points_test.zig");
    _ = @import("tests/marketing_campaign_test.zig");
    _ = @import("tests/marketing_growth_test.zig");
    _ = @import("tests/payment_test.zig");
    _ = @import("tests/cloud_test.zig");
    _ = @import("tests/shop_core_test.zig");
    _ = @import("tests/shop_outlet_test.zig");
    _ = @import("tests/shop_payment_test.zig");
    _ = @import("tests/shop_order_ops_test.zig");
    _ = @import("tests/shop_engagement_test.zig");
    _ = @import("tests/fan_auth_test.zig");
    _ = @import("tests/request_budget_test.zig");
    _ = @import("tests/pool_metrics_test.zig");
    _ = @import("tests/pool_env_test.zig");
    _ = @import("tests/db_error_test.zig");
    _ = @import("tests/wechat_outbound_test.zig");
    _ = @import("tests/tracing_test.zig");
    _ = @import("tests/app_subscription_test.zig");
    _ = @import("tests/module_gate_test.zig");
    _ = @import("tests/apps_lifecycle_test.zig");
    _ = @import("tests/apps_manifest_test.zig");
    _ = @import("tests/apps_bridge_test.zig");
    _ = @import("tests/apps_events_test.zig");
    _ = @import("middleware_metrics.zig");
    _ = @import("modules/user/api.zig");
    _ = @import("tests/modulith_test.zig");
}
