//! chat 子域持久层 — 会话 / 消息的读写（拆分自原 AiStore，方法逐字保留）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const SessionRow = model.SessionRow;
const MessageRow = model.MessageRow;
const SessionListResult = model.SessionListResult;
const MessageListResult = model.MessageListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        pub fn dupSession(self: *Store, e: anytype) !SessionRow {
            const title = try self.allocator.dupe(u8, e.title);
            errdefer self.allocator.free(title);
            return .{
                .id = e.id,
                .user_id = e.user_id,
                .tenant_id = e.tenant_id,
                .title = title,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn dupMessage(self: *Store, e: anytype) !MessageRow {
            const role = try self.allocator.dupe(u8, e.role);
            errdefer self.allocator.free(role);
            const content = try self.allocator.dupe(u8, e.content);
            errdefer self.allocator.free(content);
            const reasoning = try self.allocator.dupe(u8, e.reasoning_content);
            errdefer self.allocator.free(reasoning);
            return .{
                .id = e.id,
                .session_id = e.session_id,
                .role = role,
                .content = content,
                .reasoning_content = reasoning,
                .created_at = e.created_at orelse 0,
            };
        }

        // ── Sessions ──

        pub fn createSession(self: *Store, user_id: i64, tenant_id: i64, title: []const u8, now: i64) !i64 {
            var row = try crud.create(self.client.ai_session, .{
                .user_id = user_id,
                .tenant_id = tenant_id,
                .title = title,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.ai_session.deinitRow(&row);
            return row.id;
        }

        pub fn listSessions(self: *Store, user_id: i64, page: usize, page_size: usize) !SessionListResult {
            const preds = self.client.ai_session.predicates;
            var q = self.client.ai_session.Query();
            defer q.deinit();
            _ = try q.Where(.{preds.user_idEQ(.{ .int = user_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{.{ .column = .{ .name = "updated_at", .desc = true } }});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(SessionRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try self.dupSession(e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        pub fn getSession(self: *Store, id: i64, user_id: i64) !?SessionRow {
            const preds = self.client.ai_session.predicates;
            var entity = (try crud.first(self.client.ai_session, .{ preds.idEQ(.{ .int = id }), preds.user_idEQ(.{ .int = user_id }) })) orelse return null;
            defer self.client.ai_session.deinitRow(&entity);
            return try self.dupSession(entity);
        }

        pub fn touchSession(self: *Store, id: i64, now: i64) !void {
            const preds = self.client.ai_session.predicates;
            _ = try crud.update(self.client.ai_session, .{ .updated_at = now }, .{preds.idEQ(.{ .int = id })});
        }

        pub fn deleteSession(self: *Store, id: i64, user_id: i64) !bool {
            const preds = self.client.ai_session.predicates;
            _ = try crud.delete(self.client.ai_session, .{ preds.idEQ(.{ .int = id }), preds.user_idEQ(.{ .int = user_id }) });
            return true;
        }

        // ── Messages ──

        pub fn addMessage(self: *Store, session_id: i64, role: []const u8, content: []const u8, reasoning_content: []const u8, now: i64) !i64 {
            var row = try crud.create(self.client.ai_message, .{
                .session_id = session_id,
                .role = role,
                .content = content,
                .reasoning_content = reasoning_content,
                .created_at = now,
            });
            defer self.client.ai_message.deinitRow(&row);
            return row.id;
        }

        pub fn listMessages(self: *Store, session_id: i64) !MessageListResult {
            const preds = self.client.ai_message.predicates;
            var q = self.client.ai_message.Query();
            defer q.deinit();
            _ = try q.Where(.{preds.session_idEQ(.{ .int = session_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{.{ .column = .{ .name = "created_at", .desc = false } }});
            var paged = try q.paged(1, 500);
            defer paged.deinit();
            var out = try self.allocator.alloc(MessageRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try self.dupMessage(e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }
    };
}
