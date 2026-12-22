//! license 子域存储：授权码 CRUD 与状态迁移（CloudStore 的 Ops 方法组，方法体逐字搬运）。

const zent = @import("zent");
const persist = @import("../../../cloud_persistence.zig");
const LicenseRow = persist.LicenseRow;
const LicenseListResult = persist.LicenseListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        fn dupLicense(self: *Store, e: anytype) !LicenseRow {
            const license_key = try self.allocator.dupe(u8, e.license_key);
            errdefer self.allocator.free(license_key);
            const status = try self.allocator.dupe(u8, e.status);
            errdefer self.allocator.free(status);
            return .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .license_key = license_key,
                .status = status,
                .expires_at = e.expires_at,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
        }

        pub fn createLicense(self: *Store, tenant_id: i64, license_key: []const u8, expires_at: i64, now: i64) !i64 {
            var b = try self.client.license.Create();
            defer b.deinit();
            _ = try b.setFieldValue("tenant_id", tenant_id);
            _ = try b.setFieldValue("license_key", license_key);
            _ = try b.setFieldValue("status", "active");
            _ = try b.setFieldValue("expires_at", expires_at);
            _ = try b.setFieldValue("created_at", now);
            _ = try b.setFieldValue("updated_at", now);
            var row = try b.Save();
            defer self.client.license.deinitRow(&row);
            return row.id;
        }

        pub fn getLicenseByKey(self: *Store, tenant_id: i64, license_key: []const u8) !?LicenseRow {
            var q = self.client.license.Query();
            defer q.deinit();
            const preds = self.client.license.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.license_keyEQ(.{ .string = license_key })});
            _ = q.Limit(1);
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer self.client.license.deinitRow(&entity);
            return try dupLicense(self, entity);
        }

        pub fn getLicenseById(self: *Store, id: i64) !?LicenseRow {
            var q = self.client.license.Query();
            defer q.deinit();
            const preds = self.client.license.predicates;
            _ = try q.Where(.{preds.idEQ(.{ .int = id })});
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer self.client.license.deinitRow(&entity);
            return try dupLicense(self, entity);
        }

        pub fn listLicenses(self: *Store, page: usize, page_size: usize, tenant_id: i64) !LicenseListResult {
            var q = self.client.license.Query();
            defer q.deinit();
            const preds = self.client.license.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});

            var paged = try q.paged(page, page_size);
            defer paged.deinit();

            var out = try self.allocator.alloc(LicenseRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try dupLicense(self, e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        pub fn setLicenseStatus(self: *Store, id: i64, status: []const u8, now: i64) !void {
            const preds = self.client.license.predicates;
            var upd = self.client.license.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .string = status });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
            _ = try upd.Save();
        }
    };
}
