//! Module service — built-in module registry + per-account bindings.
//! No HTTP/SQL leakage.

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");
const db_mod = @import("../../db.zig");

pub const AppModuleRow = persist.AppModuleRow;
pub const ModuleBindingRow = persist.ModuleBindingRow;
pub const ModuleListResult = persist.ModuleListResult;

pub const ModuleError = error{
    InvalidName,
    InvalidInput,
    InvalidStatus,
    NotFound,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
    ModuleProtected,
};

/// The built-in modules every site ships with (compile-time set).
pub const builtin_modules = [_][]const u8{
    "account", "permission", "setting", "rule",
    "member",  "message",    "module",  "payment",
};

pub fn validStatus(status: []const u8) bool {
    return std.mem.eql(u8, status, "active") or std.mem.eql(u8, status, "disabled");
}

/// 核心模块：不允许被“按租户停用”，否则会把管理员自己锁在门外（auth 停用 →
/// 无法登录；module 停用 → 无法再启回去）。moduleGate 生效之后这条是硬约束。
pub const core_modules = [_][]const u8{
    "auth", "user", "permission", "tenant", "module", "setting", "audit", "system",
};

pub fn isCoreModule(name: []const u8) bool {
    for (core_modules) |c| {
        if (std.mem.eql(u8, c, name)) return true;
    }
    return false;
}

pub const ModuleService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.ModuleStore,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.ModuleStore) ModuleService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    fn now(self: *ModuleService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    /// Register (upsert) a module in the registry.
    pub fn register(self: *ModuleService, tenant_id: i64, name: []const u8, title: []const u8, version: []const u8) ModuleError!i64 {
        if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidName;
        return self.store.upsertModule(tenant_id, name, title, version, "active", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// Seed the compile-time built-in modules (idempotent).
    pub fn seedBuiltins(self: *ModuleService, tenant_id: i64) !void {
        for (builtin_modules) |m| {
            _ = self.store.upsertModule(tenant_id, m, m, "1.0.0", "active", self.now()) catch |err| {
                // 播种是幂等的 best-effort（单个失败不阻断其余模块），但失败必须留痕。
                std.log.err("module: 内置模块播种失败 tenant={d} module={s} err={s}", .{ tenant_id, m, @errorName(err) });
            };
        }
    }

    pub fn list(self: *ModuleService, page: usize, page_size: usize, tenant_id: i64) ModuleError!ModuleListResult {
        return self.store.listModules(page, page_size, tenant_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// Update a module row by id (title/version/status; name is immutable).
    /// `status` outside active/disabled → InvalidInput; module missing or not
    /// belonging to this tenant → NotFound. Tenant scoping is enforced by the
    /// `getModuleById` existence pre-check.
    pub fn updateModule(self: *ModuleService, tenant_id: i64, id: i64, title: []const u8, version: []const u8, status: []const u8) ModuleError!void {
        if (!validStatus(status)) return error.InvalidInput;
        const row_opt = self.store.getModuleById(tenant_id, id) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已用于 db_mod.toServiceError(db_err)
        const row = row_opt orelse return error.NotFound;
        defer row.free(self.allocator);
        if (std.mem.eql(u8, status, "disabled") and isCoreModule(row.name)) return error.ModuleProtected;
        _ = self.store.updateModuleById(id, title, version, status, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// 租户级启停：有登记行且 status != active → false；无登记行 → true
    /// （向后兼容：没登记过的模块默认启用，与导航过滤的 has_bindings 语义一致）。
    pub fn isEnabled(self: *ModuleService, tenant_id: i64, module: []const u8) ModuleError!bool {
        const row_opt = self.store.getModuleByName(tenant_id, module) catch |db_err| return db_mod.toServiceError(db_err);
        const row = row_opt orelse return true;
        defer row.free(self.allocator);
        return std.mem.eql(u8, row.status, "active");
    }

    /// 按 name 启停（builtin App 的 app-module 开关入口）：无 row → upsert；有 → 改 status。
    /// 与 module gate 读的是同一张 module 表 → 单一事实来源（host_module key）。
    pub fn setEnabledByName(self: *ModuleService, tenant_id: i64, module: []const u8, enabled: bool) ModuleError!void {
        if (std.mem.trim(u8, module, " \t").len == 0) return error.InvalidName;
        const row_opt = self.store.getModuleByName(tenant_id, module) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已用于 db_mod.toServiceError(db_err)
        if (row_opt) |row| {
            defer row.free(self.allocator);
            if (!enabled and isCoreModule(row.name)) return error.ModuleProtected;
            _ = self.store.updateModuleById(row.id, row.title, row.version, if (enabled) "active" else "disabled", self.now()) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已用于 db_mod.toServiceError(db_err)
            return;
        }
        _ = self.store.upsertModule(tenant_id, module, module, "1.0.0", if (enabled) "active" else "disabled", self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn bind(self: *ModuleService, tenant_id: i64, account_id: i64, module: []const u8, status: []const u8) ModuleError!i64 {
        if (std.mem.trim(u8, module, " \t").len == 0) return error.InvalidName;
        if (!validStatus(status)) return error.InvalidStatus;
        return self.store.bind(tenant_id, account_id, module, status, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn unbind(self: *ModuleService, tenant_id: i64, account_id: i64, module: []const u8) ModuleError!void {
        self.store.unbind(tenant_id, account_id, module) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// Read the per-account config blob for a bound module. Returns a
    /// caller-owned string, or null when the module is not bound.
    pub fn getConfig(self: *ModuleService, allocator: std.mem.Allocator, tenant_id: i64, account_id: i64, module: []const u8) ModuleError!?[]const u8 {
        const row_opt = self.store.getBinding(tenant_id, account_id, module) catch |db_err| return db_mod.toServiceError(db_err);
        const row = row_opt orelse return null;
        defer row.free(self.store.allocator);
        return allocator.dupe(u8, row.config) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// Set (or upsert) the per-account config blob for a module binding.
    pub fn setConfig(self: *ModuleService, tenant_id: i64, account_id: i64, module: []const u8, config: []const u8) ModuleError!i64 {
        if (std.mem.trim(u8, module, " \t").len == 0) return error.InvalidName;
        return self.store.setBindingConfig(tenant_id, account_id, module, config, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn accountModules(self: *ModuleService, tenant_id: i64, account_id: i64) ModuleError![]ModuleBindingRow {
        return self.store.listBindings(tenant_id, account_id) catch |db_err| return db_mod.toServiceError(db_err);
    }
};
