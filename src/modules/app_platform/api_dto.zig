//! apps API 顶层 DTO / 请求体（从 api.zig 拆出，控制文件大小）。

pub const AppDto = struct {
    id: i64,
    slug: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    base_url: []const u8,
    status: []const u8,
    trial_days: i64,
    subscription_status: []const u8,
    plan_code: []const u8,
    expires_at: i64,
    active: bool,
    install_state: []const u8,
    install_error: []const u8,
};

pub const PlanDto = struct {
    id: i64,
    slug: []const u8,
    code: []const u8,
    title: []const u8,
    price_cents: i64,
    days: i64,
    /// 逗号分隔的 module 名；空 = 全部。
    modules: []const u8 = "",
};

pub const SubscriptionDto = struct {
    slug: []const u8,
    plan_code: []const u8,
    status: []const u8,
    started_at: i64,
    expires_at: i64,
    trial: bool,
    active: bool,
};

pub const ReceiptDto = struct {
    id: i64,
    slug: []const u8,
    plan_code: []const u8,
    amount_cents: i64,
    days: i64,
    note: []const u8,
    created_at: i64,
};

pub const RegisterReq = struct {
    slug: []const u8,
    name: []const u8,
    version: []const u8 = "1.0.0",
    description: []const u8 = "",
    base_url: []const u8 = "",
    secret: []const u8 = "",
    trial_days: i64 = 0,
    manifest: []const u8 = "{}",
};

pub const PlanReq = struct {
    code: []const u8,
    title: []const u8 = "",
    price_cents: i64,
    days: i64 = 30,
    /// null = 不改；"" = 全部 module；"alpha,beta" = 限定。
    modules: ?[]const u8 = null,
};

pub const SubscribeReq = struct {
    plan_code: []const u8,
    note: []const u8 = "",
};

pub const StatusReq = struct {
    status: []const u8,
};
