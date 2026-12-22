//! license 子域服务：授权码签发/校验/列表/撤销 + 站点授权状态（远端 zweq-cloud 校验）。
//! 方法正文逐字搬运自原 cloud/service.zig；宿主 CloudService 在 composition root
//! （src/cloud_service.zig），此处提供方法，由宿主按原名桥接。

const std = @import("std");
const zigmodu = @import("zmodu");
const db_mod = @import("../../../db.zig");
const host = @import("../../../cloud_service.zig");

const CloudService = host.CloudService;
const CloudError = host.CloudError;
const LicenseRow = host.LicenseRow;
const LicenseListResult = host.LicenseListResult;
const objField = host.objField;
const objString = host.objString;
const objBool = host.objBool;

/// 当前站点是否已授权（licenseGuard 中间件据此锁功能）。
/// 宽限期：曾成功授权、当前校验失败但仍在宽限天数内 → 放行。
pub fn isLicensed(self: *const CloudService) bool {
    if (self.license_valid.load(.acquire)) return true;
    const last_ok = self.last_success_at.load(.acquire);
    if (last_ok > 0 and self.grace_days > 0) {
        const now_secs = zigmodu.time.wallClockSeconds(self.io);
        if (now_secs - last_ok < self.grace_days * 86400) return true;
    }
    return false;
}

/// 设置宽限天数（启动时从站点设置 `cloud_license_grace_days` 读入）。
pub fn setGraceDays(self: *CloudService, days: i64) void {
    self.grace_days = @max(0, days);
}

/// 设置站点授权码（启动时从站点设置 `cloud_license_key` 读入）。
/// dupe 一份，避免引用被释放的查询结果。
pub fn setSiteLicenseKey(self: *CloudService, key: []const u8) !void {
    if (self.site_license_key.len > 0) self.allocator.free(self.site_license_key);
    self.site_license_key = try self.allocator.dupe(u8, key);
}

/// 向远端 zweq-cloud 校验站点授权码并更新 license_valid。
/// - 本地模式：恒 licensed（本地不锁）。
/// - 远端模式：无授权码或校验失败/过期/无效 → licensed=false（fail-closed）。
///   校验成功记录 last_success_at（宽限期基准）；失败不覆盖该基准。
pub fn checkSiteLicense(self: *CloudService) void {
    if (!self.isRemote()) {
        self.license_valid.store(true, .release);
        self.license_checked_at.store(self.now(), .release);
        return;
    }
    if (self.site_license_key.len == 0) {
        self.license_valid.store(false, .release);
        self.license_checked_at.store(self.now(), .release);
        return;
    }
    const ok = self.verifyLicenseRemote(self.allocator, self.site_license_key) catch false;
    self.license_valid.store(ok, .release);
    if (ok) self.last_success_at.store(self.now(), .release);
    self.license_checked_at.store(self.now(), .release);
}

/// Generate a license key `WEQ-XXXXXXXX-XXXXXXXX-XXXXXXXX`.
fn genLicenseKey(self: *CloudService, allocator: std.mem.Allocator) ![]const u8 {
    var r: [12]u8 = undefined;
    {
        var file = try std.Io.Dir.cwd().openFile(self.io, "/dev/urandom", .{});
        errdefer file.close(self.io);
        const read = try file.readPositionalAll(self.io, &r, 0);
        if (read != r.len) return error.Unexpected;
    }
    return std.fmt.allocPrint(allocator, "WEQ-{x:0>8}-{x:0>8}-{x:0>8}", .{
        std.mem.readInt(u32, r[0..4], .little),
        std.mem.readInt(u32, r[4..8], .little),
        std.mem.readInt(u32, r[8..12], .little),
    });
}

/// Issue a new license valid for `days`. Returns the row (caller frees).
pub fn generateLicense(self: *CloudService, allocator: std.mem.Allocator, tenant_id: i64, days: i64) CloudError!LicenseRow {
    if (days <= 0) return error.InvalidDays;
    const key = genLicenseKey(self, allocator) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：下方 `_ = … db_err …` 的 `_ =` 是丢弃返回值，err 已用
    defer allocator.free(key);
    const expires_at = self.now() + days * 86400;
    _ = self.store.createLicense(tenant_id, key, expires_at, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    const row_opt = self.store.getLicenseByKey(tenant_id, key) catch |db_err| return db_mod.toServiceError(db_err);
    return row_opt orelse error.NotFound;
}

/// Verify a license is active and unexpired.
pub fn verifyLicense(self: *CloudService, tenant_id: i64, license_key: []const u8) CloudError!bool {
    const row_opt = self.store.getLicenseByKey(tenant_id, license_key) catch |db_err| return db_mod.toServiceError(db_err);
    const row = row_opt orelse return error.InvalidLicense;
    defer row.free(self.allocator);
    if (std.mem.eql(u8, row.status, "revoked")) return error.InvalidLicense;
    if (row.expires_at > 0 and self.now() > row.expires_at) {
        // 过期状态回写失败不影响本次判定（下面仍返回 LicenseExpired），
        // 状态会在下次校验时重试写入。
        self.store.setLicenseStatus(row.id, "expired", self.now()) catch {}; // audit: ignore b10 — 过期状态回写失败不影响本次判定（下次校验重试）
        return error.LicenseExpired;
    }
    if (!std.mem.eql(u8, row.status, "active")) return error.InvalidLicense;
    return true;
}

pub fn listLicenses(self: *CloudService, page: usize, page_size: usize, tenant_id: i64) CloudError!LicenseListResult {
    return self.store.listLicenses(page, page_size, tenant_id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn revokeLicense(self: *CloudService, id: i64) CloudError!void {
    self.store.setLicenseStatus(id, "revoked", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

/// 用远端 zweq-cloud 校验授权码（POST `{base}/cloud/licenses/verify`）。
/// 返回 true = 有效；无效/过期映射为 InvalidLicense / LicenseExpired。
/// 低频管理面可保持同步：后台手动校验是低频操作；zwechat client 同步
/// 阻塞且不支持 per-request 超时配置。周期校验 checkSiteLicense 跑在
/// 主循环线程，不占 io 线程。
pub fn verifyLicenseRemote(self: *CloudService, allocator: std.mem.Allocator, license_key: []const u8) CloudError!bool {
    const url = std.fmt.allocPrint(allocator, "{s}/cloud/licenses/verify", .{self.remote_base_url}) catch |db_err| return db_mod.toServiceError(db_err);
    defer allocator.free(url);
    const body = std.fmt.allocPrint(allocator, "{{\"key\":\"{s}\"}}", .{license_key}) catch |db_err| return db_mod.toServiceError(db_err);
    defer allocator.free(body);

    var client = self.newRemoteClient();
    defer client.deinit();
    const resp = client.postJSON(url, body) catch return error.RemoteUnavailable;
    defer allocator.free(resp);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp, .{}) catch return error.RemoteUnavailable;
    defer parsed.deinit();
    const data = objField(parsed.value, "data") orelse return error.RemoteUnavailable;
    const valid = objBool(data, "valid") orelse false;
    if (!valid) {
        const reason = objString(data, "reason") orelse "";
        if (std.mem.eql(u8, reason, "expired")) return error.LicenseExpired;
        return error.InvalidLicense;
    }
    return true;
}
