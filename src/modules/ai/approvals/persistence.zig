//! approvals 子域持久层 — 人工审批与 run 审计/配额查询（拆分自原 AiStore，方法逐字保留）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ApprovalRow = model.ApprovalRow;
const RunRow = model.RunRow;
const ApprovalListResult = model.ApprovalListResult;
const RunListResult = model.RunListResult;
const QuotaAgg = model.QuotaAgg;

pub fn Ops(comptime Store: type) type {
    return struct {
        pub fn dupApproval(self: *Store, e: anytype) !ApprovalRow {
            const skill_name = try self.allocator.dupe(u8, e.skill_name);
            errdefer self.allocator.free(skill_name);
            const args = try self.allocator.dupe(u8, e.args);
            errdefer self.allocator.free(args);
            const status = try self.allocator.dupe(u8, e.status);
            errdefer self.allocator.free(status);
            return .{
                .id = e.id,
                .session_id = e.session_id,
                .requested_by = e.requested_by,
                .skill_name = skill_name,
                .args = args,
                .status = status,
                .approved_by = e.approved_by,
                .approved_at = e.approved_at,
                .created_at = e.created_at orelse 0,
            };
        }

        pub fn dupRun(self: *Store, e: anytype) !RunRow {
            const kind = try self.allocator.dupe(u8, e.kind);
            errdefer self.allocator.free(kind);
            const prompt = try self.allocator.dupe(u8, e.prompt);
            errdefer self.allocator.free(prompt);
            const model_name = try self.allocator.dupe(u8, e.model);
            errdefer self.allocator.free(model_name);
            const status = try self.allocator.dupe(u8, e.status);
            errdefer self.allocator.free(status);
            const err = try self.allocator.dupe(u8, e.err_msg);
            errdefer self.allocator.free(err);
            return .{
                .id = e.id,
                .session_id = e.session_id,
                .user_id = e.user_id,
                .tenant_id = e.tenant_id,
                .kind = kind,
                .prompt = prompt,
                .model = model_name,
                .tokens_in = e.tokens_in,
                .tokens_out = e.tokens_out,
                .steps = e.steps,
                .tool_calls = e.tool_calls,
                .tool_errors = e.tool_errors,
                .status = status,
                .err = err,
                .created_at = e.created_at orelse 0,
            };
        }

        // ── Approvals ──

        pub fn createApproval(self: *Store, session_id: i64, requested_by: i64, skill_name: []const u8, args: []const u8, now: i64) !i64 {
            var row = try crud.create(self.client.ai_approval, .{
                .session_id = session_id,
                .requested_by = requested_by,
                .skill_name = skill_name,
                .args = args,
                .status = "pending",
                .approved_by = @as(i64, 0),
                .approved_at = @as(i64, 0),
                .created_at = now,
            });
            defer self.client.ai_approval.deinitRow(&row);
            return row.id;
        }

        pub fn listApprovals(self: *Store, status: ?[]const u8, page: usize, page_size: usize) !ApprovalListResult {
            var q = self.client.ai_approval.Query();
            defer q.deinit();
            if (status) |s| {
                if (s.len > 0) {
                    const preds = self.client.ai_approval.predicates;
                    _ = try q.Where(.{preds.statusEQ(.{ .string = s })});
                }
            }
            _ = try q.OrderBy(&[_]zent.sql.Order{.{ .column = .{ .name = "created_at", .desc = true } }});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(ApprovalRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try self.dupApproval(e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        pub fn getApproval(self: *Store, id: i64) !?ApprovalRow {
            const preds = self.client.ai_approval.predicates;
            var entity = (try crud.first(self.client.ai_approval, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer self.client.ai_approval.deinitRow(&entity);
            return try self.dupApproval(entity);
        }

        /// 乐观锁:仅当仍为 pending 时更新,返回受影响行数(0 = 已被并发处理)。
        pub fn resolveApproval(self: *Store, id: i64, status: []const u8, approved_by: i64, now: i64) !usize {
            const preds = self.client.ai_approval.predicates;
            return crud.update(self.client.ai_approval, .{
                .status = status,
                .approved_by = approved_by,
                .approved_at = now,
            }, .{ preds.idEQ(.{ .int = id }), preds.statusEQ(.{ .string = "pending" }) });
        }

        // ── Runs (audit / metrics / quota) ──

        pub fn createRun(self: *Store, session_id: i64, user_id: i64, tenant_id: i64, kind: []const u8, prompt: []const u8, model_name: []const u8, tokens_in: i64, tokens_out: i64, steps: i64, tool_calls: i64, tool_errors: i64, status: []const u8, err: []const u8, now: i64) !i64 {
            var row = try crud.create(self.client.ai_run, .{
                .session_id = session_id,
                .user_id = user_id,
                .tenant_id = tenant_id,
                .kind = kind,
                .prompt = prompt,
                .model = model_name,
                .tokens_in = tokens_in,
                .tokens_out = tokens_out,
                .steps = steps,
                .tool_calls = tool_calls,
                .tool_errors = tool_errors,
                .status = status,
                .err_msg = err,
                .created_at = now,
            });
            defer self.client.ai_run.deinitRow(&row);
            return row.id;
        }

        pub fn listRuns(self: *Store, user_id: ?i64, page: usize, page_size: usize) !RunListResult {
            var q = self.client.ai_run.Query();
            defer q.deinit();
            if (user_id) |uid| {
                const preds = self.client.ai_run.predicates;
                _ = try q.Where(.{preds.user_idEQ(.{ .int = uid })});
            }
            _ = try q.OrderBy(&[_]zent.sql.Order{.{ .column = .{ .name = "created_at", .desc = true } }});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(RunRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try self.dupRun(e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        /// Number of runs by `user_id` since `since` (rolling daily quota).
        pub fn runCountForUser(self: *Store, user_id: i64, since: i64) !i64 {
            const preds = self.client.ai_run.predicates;
            var q = self.client.ai_run.Query();
            defer q.deinit();
            _ = try q.Where(.{preds.user_idEQ(.{ .int = user_id })});
            _ = try q.Where(.{preds.created_atGTE(.{ .int = since })});
            return try q.Count();
        }

        /// Sum of tokens consumed by `user_id` since `since` (daily quota).
        /// 滚动窗口内的 token 消耗合计（供 token 额度检查；目前只接了 run 计数额度，
        /// 这个按 token 的口径尚未接线）。
        ///
        /// 用 `SumOrZero` 而不是 `Sum`：窗口内**零行**时 SQL 的 `SUM()` 返回 NULL，
        /// `Sum` 对 NULL 报错——zent 0.72 报 `TypeMismatch`，0.73 起改名为
        /// `error.EmptyAggregate`（两个名字都表示"没有数据"，但对"这个用户今天还没
        /// 跑过"这种最常见情况来说，正确答案是 0 而不是失败）。`Sum` 留给"空集属于
        /// 异常"的场景。
        pub fn quotaForUser(self: *Store, user_id: i64, since: i64) !QuotaAgg {
            const preds = self.client.ai_run.predicates;
            var q = self.client.ai_run.Query();
            defer q.deinit();
            _ = try q.Where(.{preds.user_idEQ(.{ .int = user_id })});
            _ = try q.Where(.{preds.created_atGTE(.{ .int = since })});
            return .{
                .tokens_in = @intFromFloat(try q.SumOrZero("tokens_in")),
                .tokens_out = @intFromFloat(try q.SumOrZero("tokens_out")),
            };
        }
    };
}
