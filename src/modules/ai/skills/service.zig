//! skills 子域服务 — 平台技能注册与内置只读/审批型技能处理器（拆分自原 AiService，正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const ai = zigmodu.ai;

const host = @import("../../../ai_service.zig");
const AiService = host.AiService;
const SkillsRefs = host.SkillsRefs;
const PERM_ADMIN = host.PERM_ADMIN;
const objString = host.objString;
const objInt = host.objInt;

// ── Skills ─────────────────────────────────────────────────────────────

pub fn registerSkills(self: *AiService) !void {
    const tools = [_]ai.Tool{
        .{
            .name = "zweq_user_search",
            .action = .read,
            .description = "按关键词搜索平台用户,返回 ID/姓名/邮箱/角色/租户",
            .parameters = &.{
                .{ .name = "keyword", .type = .string, .description = "姓名或邮箱关键词", .required = true },
            },
            .required_permission = PERM_ADMIN,
            .handler = skillUserSearch,
        },
        .{
            .name = "zweq_task_stats",
            .action = .read,
            .description = "获取后台任务队列统计(pending/claimed/done/failed/canceled)",
            .parameters = &.{},
            .required_permission = PERM_ADMIN,
            .handler = skillTaskStats,
        },
        .{
            .name = "zweq_audit_search",
            .action = .read,
            .description = "按操作类型/关键词检索审计日志(最近 limit 条)",
            .parameters = &.{
                .{ .name = "action", .type = .string, .description = "操作类型前缀,如 user.", .required = false },
                .{ .name = "keyword", .type = .string, .description = "详情关键词", .required = false },
                .{ .name = "limit", .type = .number, .description = "返回条数(1-50,默认10)", .required = false },
            },
            .required_permission = PERM_ADMIN,
            .handler = skillAuditSearch,
        },
        .{
            .name = "zweq_tenant_list",
            .action = .read,
            .description = "列出全部租户(ID/名称/状态)",
            .parameters = &.{},
            .required_permission = PERM_ADMIN,
            .handler = skillTenantList,
        },
        .{
            .name = "zweq_notify_send",
            .action = .propose,
            .description = "向指定用户发送站内通知(需管理员审批)",
            .parameters = &.{
                .{ .name = "user_id", .type = .number, .description = "目标用户 ID", .required = true },
                .{ .name = "title", .type = .string, .description = "标题", .required = true },
                .{ .name = "body", .type = .string, .description = "正文", .required = true },
                .{ .name = "kind", .type = .string, .description = "info/success/warning/error", .required = false },
            },
            .required_permission = PERM_ADMIN,
            .handler = skillNotifySend,
        },
    };
    for (tools) |t| try self.registry.register(t);
}

fn refsOf(ctx: *ai.SkillContext) !*SkillsRefs {
    return @ptrCast(@alignCast(ctx.userdata orelse return error.MissingSkillContext)); // audit: ignore b21 — userdata 是 AiService.refs 的地址（随 service 存活），非共享 map
}

fn skillUserSearch(ctx: *ai.SkillContext, args: std.json.Value) anyerror!std.json.Value {
    try ctx.checkDeadline();
    const refs = try refsOf(ctx);
    const kw = objString(args, "keyword") orelse return error.InvalidArgs;
    var result = try refs.user_store.listUsers(1, 20, kw, null, null, false);
    // 行由 store 分配器(gpa)分配，ctx.allocator 是连接 arena(free 是 no-op)→ 用拥有者释放
    defer refs.user_store.freeList(&result);

    var arr = std.json.Array.init(ctx.allocator);
    for (result.items) |u| {
        var o = std.json.ObjectMap{};
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "id"), .{ .integer = u.id });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "name"), .{ .string = try ctx.allocator.dupe(u8, u.name) });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "email"), .{ .string = try ctx.allocator.dupe(u8, u.email) });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "admin"), .{ .bool = u.admin });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "tenant_id"), .{ .integer = u.tenant_id });
        try arr.append(.{ .object = o });
    }
    var obj = std.json.ObjectMap{};
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "total"), .{ .integer = result.total });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "users"), .{ .array = arr });
    return .{ .object = obj };
}

fn skillTaskStats(ctx: *ai.SkillContext, _: std.json.Value) anyerror!std.json.Value {
    try ctx.checkDeadline();
    const refs = try refsOf(ctx);
    const c = try refs.task_store.countByStatus();
    var obj = std.json.ObjectMap{};
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "pending"), .{ .integer = c.pending });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "claimed"), .{ .integer = c.claimed });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "done"), .{ .integer = c.done });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "failed"), .{ .integer = c.failed });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "canceled"), .{ .integer = c.canceled });
    return .{ .object = obj };
}

fn skillAuditSearch(ctx: *ai.SkillContext, args: std.json.Value) anyerror!std.json.Value {
    try ctx.checkDeadline();
    const refs = try refsOf(ctx);
    const action = objString(args, "action");
    const keyword = objString(args, "keyword");
    var limit: usize = 10;
    if (objInt(args, "limit")) |n| {
        if (n > 0) limit = @intCast(@min(n, 50));
    }
    var result = try refs.audit_store.list(1, limit, .{ .action = action, .keyword = keyword });
    // 行由 store 分配器(gpa)分配，ctx.allocator 是连接 arena(free 是 no-op)→ 用拥有者释放
    defer result.free(refs.audit_store.allocator);

    var arr = std.json.Array.init(ctx.allocator);
    for (result.items) |r| {
        var o = std.json.ObjectMap{};
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "id"), .{ .integer = r.id });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "action"), .{ .string = try ctx.allocator.dupe(u8, r.action) });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "actor"), .{ .string = try ctx.allocator.dupe(u8, r.actor_name) });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "detail"), .{ .string = try ctx.allocator.dupe(u8, r.detail) });
        try arr.append(.{ .object = o });
    }
    var obj = std.json.ObjectMap{};
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "total"), .{ .integer = result.total });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "entries"), .{ .array = arr });
    return .{ .object = obj };
}

fn skillTenantList(ctx: *ai.SkillContext, _: std.json.Value) anyerror!std.json.Value {
    try ctx.checkDeadline();
    const refs = try refsOf(ctx);
    var result = try refs.tenant_store.list(1, 100, "", "");
    // 行由 store 分配器(gpa)分配，ctx.allocator 是连接 arena(free 是 no-op)→ 用拥有者释放
    defer result.free(refs.tenant_store.allocator);

    var arr = std.json.Array.init(ctx.allocator);
    for (result.items) |t| {
        var o = std.json.ObjectMap{};
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "id"), .{ .integer = t.id });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "name"), .{ .string = try ctx.allocator.dupe(u8, t.name) });
        try o.put(ctx.allocator, try ctx.allocator.dupe(u8, "status"), .{ .string = try ctx.allocator.dupe(u8, t.status) });
        try arr.append(.{ .object = o });
    }
    var obj = std.json.ObjectMap{};
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "tenants"), .{ .array = arr });
    return .{ .object = obj };
}

fn skillNotifySend(ctx: *ai.SkillContext, args: std.json.Value) anyerror!std.json.Value {
    try ctx.checkDeadline();
    const refs = try refsOf(ctx);
    if (objInt(args, "user_id") == null) return error.InvalidArgs;
    if (objString(args, "title") == null) return error.InvalidArgs;
    if (objString(args, "body") == null) return error.InvalidArgs;
    const kind = objString(args, "kind");
    if (kind) |k| {
        if (!std.mem.eql(u8, k, "info") and !std.mem.eql(u8, k, "success") and !std.mem.eql(u8, k, "warning") and !std.mem.eql(u8, k, "error")) return error.InvalidArgs;
    }

    const args_json = try std.json.Stringify.valueAlloc(ctx.allocator, args, .{});
    errdefer ctx.allocator.free(args_json);
    const session_id = ctx.run_id orelse "0";
    const sid = std.fmt.parseInt(i64, session_id, 10) catch 0;
    const now_sec = @divTrunc(zigmodu.time.monotonicNowMilliseconds(), 1000);
    const approval_id = try refs.ai_store.createApproval(sid, ctx.user_id orelse 0, "zweq_notify_send", args_json, now_sec);

    var obj = std.json.ObjectMap{};
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "status"), .{ .string = try ctx.allocator.dupe(u8, "pending_approval") });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "approval_id"), .{ .integer = approval_id });
    try obj.put(ctx.allocator, try ctx.allocator.dupe(u8, "message"), .{ .string = try ctx.allocator.dupe(u8, "操作已提交审批,等待管理员批准") });
    return .{ .object = obj };
}
