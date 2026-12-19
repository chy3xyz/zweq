//! App Bridge capability contract —— 单一契约源。
//!
//! 每个 capability 的 name / version / HTTP method / 是否幂等 / 描述 都只在这里写一份：
//!   - bridge.zig dispatch 用 contract.indexOf 决定走哪个实现（switch(cap_idx)）；
//!   - GET /api/v1/apps/{slug}/bridge 用 contract.all 做 discovery；
//!   - 闸门 + 单测拿它做 contract test。
//!
//! 改契约 = 改这个文件（加能力时同步在 dispatch 的 switch 里加一个 case）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;

/// 契约整体版本（discovery 返回；破坏性变更时 +1）。
pub const api_version = "2026-12-19";

pub const Capability = struct {
    name: []const u8,
    version: u16 = 1,
    method: http.Method,
    /// true = 只读/可安全重试；false = 写型（调用方不得盲目重试）。
    idempotent: bool = true,
    description: []const u8 = "",
};

pub const all: []const Capability = &.{
    .{ .name = "audit.log", .method = .POST, .idempotent = false, .description = "写一条审计日志 {action, detail}" },
    .{ .name = "setting.get", .method = .GET, .description = "读站点 setting ?key=" },
    .{ .name = "user.get", .method = .GET, .description = "用户最小安全字段 ?id=" },
    .{ .name = "member.fan", .method = .GET, .description = "粉丝/会员 ?account_id=&openid=" },
    .{ .name = "task.enqueue", .method = .POST, .idempotent = false, .description = "入队 app.<slug>.<action> 任务 {name,payload,delay_seconds}" },
    .{ .name = "payment.wallet", .method = .GET, .description = "钱包余额 ?account_id=&fan_id=" },
    .{ .name = "coupon.userlist", .method = .GET, .description = "用户券列表 ?account_id=&openid=&page=&page_size=" },
    .{ .name = "member_card.view", .method = .GET, .description = "会员卡视图 ?account_id=&openid=" },
    .{ .name = "distribution.get", .method = .GET, .description = "分销员 ?account_id=&openid=" },
    .{ .name = "bridge.batch", .method = .POST, .idempotent = false, .description = "批量调用 bridge 能力（≤20）{calls:[{capability,query?,body?}]}" },
    .{ .name = "member.fan.login", .method = .POST, .idempotent = false, .description = "C 端粉丝登录：fan get-or-create + 签 fan token {account_id, openid}" },
};

pub fn indexOf(name: []const u8) ?usize {
    for (all, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    return null;
}

pub fn find(name: []const u8) ?Capability {
    const i = indexOf(name) orelse return null;
    return all[i];
}
