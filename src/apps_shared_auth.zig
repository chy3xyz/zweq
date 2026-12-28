//! App API 共享的鉴权 / 审计辅助（10 个 builtin App 共用）。
//!
//! 与具体 domain 无关；shop 由顶层 ShopApi 的同名方法转发暴露，其余 App 的
//! api.zig 以薄包裹 fn 转发，调用面 `ApiT.xxx` / 原本地 fn 名保持不变。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("apps_core.zig").middleware.auth;

pub fn setAuditActor(comptime ApiT: type, ctx: *http.Context, self: *ApiT) !void {
    if (ctx.getAttr("audit_actor")) |a| {
        if (a.len > 0) return; // tokenVersionGuard 已查到同一行
    }
    const uid = ctx.userIdInt(i64) orelse return;
    const row_opt = self.user_svc.getUserById(uid) catch return;
    const row = row_opt orelse return;
    defer row.free(self.user_svc.store.allocator);
    try ctx.setAttr("audit_actor", row.name);
}

pub fn requireAdmin(comptime ApiT: type, ctx: *http.Context, self: *ApiT) !?i64 {
    const uid = ctx.userIdInt(i64) orelse {
        try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
        return null;
    };
    const row_opt = self.user_svc.getUserById(uid) catch {
        try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
        return null;
    };
    const row = row_opt orelse {
        try ctx.sendErrorResponse(401, 401, "未登录或登录已过期");
        return null;
    };
    // 用户行由 UserStore 的分配器 dupe，用拥有者分配器释放。
    defer row.free(self.user_svc.store.allocator);
    if (!row.admin) {
        try ctx.sendErrorResponse(403, 403, "需要管理员权限");
        return null;
    }
    try ctx.setAttr("audit_actor", row.name);
    return uid;
}

pub fn tenantScope(comptime ApiT: type, ctx: *http.Context, self: *ApiT) i64 {
    return mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
}

/// 从 Authorization 头解析 C-token 的 openid（无/非法 → null）。
/// 返回 owned sub（调用方负责 free）；payload 内部在此释放。
pub fn cOpenid(comptime ApiT: type, ctx: *http.Context, self: *ApiT) ?[]const u8 {
    const header = ctx.headers.get("authorization") orelse return null;
    if (header.len < 7 or !std.mem.startsWith(u8, header, "Bearer ")) return null;
    const token = header[7..];
    const payload = self.user_svc.sec.module.verifyToken(token) catch return null;
    defer {
        // payload 的各字段由安全模块（验签方）分配，用它自己的分配器释放。
        const sec_alloc = self.user_svc.sec.module.allocator;
        sec_alloc.free(payload.sub);
        sec_alloc.free(payload.iss);
        sec_alloc.free(payload.aud);
        for (payload.roles) |r| sec_alloc.free(r);
        sec_alloc.free(payload.roles);
    }
    // roles 含 fan 才是 C 端 token。
    var is_fan = false;
    for (payload.roles) |r| {
        if (std.mem.eql(u8, r, "fan")) {
            is_fan = true;
            break;
        }
    }
    if (!is_fan) return null;
    return self.svc.allocator.dupe(u8, payload.sub) catch null;
}
