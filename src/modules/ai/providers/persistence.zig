//! providers 子域持久层 — Provider CRUD（拆分自原 AiStore，方法逐字保留）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ProviderRow = model.ProviderRow;
const ProviderListResult = model.ProviderListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        pub fn dupProvider(self: *Store, e: anytype) !ProviderRow {
            const name = try self.allocator.dupe(u8, e.name);
            errdefer self.allocator.free(name);
            const endpoint = try self.allocator.dupe(u8, e.endpoint);
            errdefer self.allocator.free(endpoint);
            const keys = try self.allocator.dupe(u8, e.api_keys_encrypted);
            errdefer self.allocator.free(keys);
            const models = try self.allocator.dupe(u8, e.models);
            errdefer self.allocator.free(models);
            const fb = try self.allocator.dupe(u8, e.fallback_providers);
            errdefer self.allocator.free(fb);
            return .{
                .id = e.id,
                .name = name,
                .endpoint = endpoint,
                .api_keys_encrypted = keys,
                .models = models,
                .fallback_providers = fb,
                .enabled = e.enabled,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn createProvider(self: *Store, name: []const u8, endpoint: []const u8, api_keys_encrypted: []const u8, models: []const u8, fallback_providers: []const u8, enabled: bool, now: i64) !i64 {
            var row = try crud.create(self.client.ai_provider, .{
                .name = name,
                .endpoint = endpoint,
                .api_keys_encrypted = api_keys_encrypted,
                .models = models,
                .fallback_providers = fallback_providers,
                .enabled = enabled,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.ai_provider.deinitRow(&row);
            return row.id;
        }

        pub fn updateProvider(self: *Store, id: i64, name: []const u8, endpoint: []const u8, api_keys_encrypted: []const u8, models: []const u8, fallback_providers: []const u8, enabled: bool, now: i64) !void {
            const preds = self.client.ai_provider.predicates;
            _ = try crud.update(self.client.ai_provider, .{
                .name = name,
                .endpoint = endpoint,
                .api_keys_encrypted = api_keys_encrypted,
                .models = models,
                .fallback_providers = fallback_providers,
                .enabled = enabled,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = id })});
        }

        pub fn listProviders(self: *Store, page: usize, page_size: usize) !ProviderListResult {
            var q = self.client.ai_provider.Query();
            defer q.deinit();
            _ = try q.OrderBy(&[_]zent.sql.Order{.{ .column = .{ .name = "name", .desc = false } }});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(ProviderRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try self.dupProvider(e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        pub fn getProvider(self: *Store, id: i64) !?ProviderRow {
            const preds = self.client.ai_provider.predicates;
            var entity = (try crud.first(self.client.ai_provider, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer self.client.ai_provider.deinitRow(&entity);
            return try self.dupProvider(entity);
        }

        pub fn getProviderByName(self: *Store, name: []const u8) !?ProviderRow {
            const preds = self.client.ai_provider.predicates;
            var entity = (try crud.first(self.client.ai_provider, .{preds.nameEQ(.{ .string = name })})) orelse return null;
            defer self.client.ai_provider.deinitRow(&entity);
            return try self.dupProvider(entity);
        }

        pub fn deleteProvider(self: *Store, id: i64) !void {
            const preds = self.client.ai_provider.predicates;
            _ = try crud.delete(self.client.ai_provider, .{preds.idEQ(.{ .int = id })});
        }
    };
}
