//! approvals 子域服务 — 配额计数与人工审批执行（拆分自原 AiService，正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const host = @import("../../../ai_service.zig");
const AiService = host.AiService;
const objInt = host.objInt;
const objString = host.objString;

// ── Quota / approvals ──────────────────────────────────────────────────

pub fn runCountToday(self: *AiService, user_id: i64) !i64 {
    const now = zigmodu.time.wallClockSeconds(self.io);
    return self.store.runCountForUser(user_id, now - 24 * 3600);
}

/// Approve a pending approval. For `zweq_notify_send` this performs
/// the actual notification. Returns false when already resolved.
pub fn approve(self: *AiService, allocator: std.mem.Allocator, id: i64, approved_by: i64, do_approve: bool) !bool {
    const row_opt = try self.store.getApproval(id);
    const row = row_opt orelse return false;
    // approval 行归 store 分配器（调用方传的是请求 arena）。
    defer row.free(self.store.allocator);
    if (!std.mem.eql(u8, row.status, "pending")) return false;

    const now = zigmodu.time.wallClockSeconds(self.io);
    const new_status: []const u8 = if (do_approve) "approved" else "rejected";
    const affected = try self.store.resolveApproval(id, new_status, approved_by, now);
    if (affected == 0) return false;

    // 审批处置写入平台审计日志(合规)。
    const now_s = zigmodu.time.wallClockSeconds(self.io);
    var detail_buf: [160]u8 = undefined;
    const detail = try std.fmt.bufPrint(&detail_buf, "AI 审批 {s}: {s} #{d}", .{ if (do_approve) "批准" else "拒绝", row.skill_name, id });
    _ = self.refs.audit_store.create(approved_by, "", "ai.approval", "ai_approval", id, detail, "", true, 0, now_s) catch |err| {
        std.log.err("[audit] write failed for action {s}: {s}", .{ "ai.approval", @errorName(err) });
    };

    if (do_approve and std.mem.eql(u8, row.skill_name, "zweq_notify_send")) {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.args, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        const uid = objInt(parsed.value, "user_id") orelse return error.InvalidArgs;
        const title = objString(parsed.value, "title") orelse return error.InvalidArgs;
        const body = objString(parsed.value, "body") orelse return error.InvalidArgs;
        const kind = objString(parsed.value, "kind") orelse "info";
        _ = o;
        const target = (try self.refs.user_store.getUserById(uid)) orelse return error.UserNotFound;
        // 用户行归 user store 分配器。
        defer target.free(self.refs.user_store.allocator);
        _ = try self.refs.notify_svc.notify(uid, title, body, kind);
    }
    return true;
}
