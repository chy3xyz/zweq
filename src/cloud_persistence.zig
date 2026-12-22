//! cloud 共享持久层内核（composition root）—— 授权码 + 应用市场 + 动态表。
//!
//! 正身类型（Client / infos / 行类型）在 src/ 顶层（zmodu composition root）：
//! 子域（license / market）只能 import 本文件，不能 import 组合层；
//! 原 `cloud/persistence.zig` 保留为 re-export 门面，`cloud.persistence.*` 引用面不变。
//! 方法按子域分在 <domain>/persistence.zig（`Ops(comptime Store: type)` 方法组），
//! 此处按原名桥接。

const std = @import("std");
const zent = @import("zent");
const schema = @import("schema.zig");
const license_model = @import("modules/cloud/license/model.zig");
const market_model = @import("modules/cloud/market/model.zig");

const graph = zent.codegen.graph.buildGraph(&.{ license_model.License, market_model.MarketPackage, market_model.DynamicTable });
pub const infos = graph.types;
/// Shared, application-wide typed client (all schemas registered in schema.zig).
pub const Client = schema.Client;
pub const LicenseInfo = infos[0];
pub const MarketPackageInfo = infos[1];
pub const DynamicTableInfo = infos[2];

pub const LicenseRow = struct {
    id: i64,
    tenant_id: i64,
    license_key: []const u8,
    status: []const u8,
    expires_at: i64,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: LicenseRow, allocator: std.mem.Allocator) void {
        allocator.free(self.license_key);
        allocator.free(self.status);
    }
};

pub const LicenseListResult = struct {
    items: []LicenseRow,
    total: i64,

    pub fn free(self: *LicenseListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const MarketPackageRow = struct {
    id: i64,
    tenant_id: i64,
    name: []const u8,
    title: []const u8,
    version: []const u8,
    description: []const u8,
    download_url: []const u8,
    checksum: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: MarketPackageRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.title);
        allocator.free(self.version);
        allocator.free(self.description);
        allocator.free(self.download_url);
        allocator.free(self.checksum);
    }
};

pub const MarketListResult = struct {
    items: []MarketPackageRow,
    total: i64,

    pub fn free(self: *MarketListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const CloudStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) CloudStore {
        return .{ .allocator = allocator, .client = client };
    }

    // ── License（方法正文见 license/persistence.zig）──────────────────
    const license_ops = @import("modules/cloud/license/persistence.zig").Ops(@This());
    pub const createLicense = license_ops.createLicense;
    pub const getLicenseByKey = license_ops.getLicenseByKey;
    pub const getLicenseById = license_ops.getLicenseById;
    pub const listLicenses = license_ops.listLicenses;
    pub const setLicenseStatus = license_ops.setLicenseStatus;

    // ── MarketPackage（方法正文见 market/persistence.zig）──────────────
    const market_ops = @import("modules/cloud/market/persistence.zig").Ops(@This());
    pub const getPackageByName = market_ops.getPackageByName;
    pub const upsertPackage = market_ops.upsertPackage;
    pub const listMarket = market_ops.listMarket;
};

/// 动态表元数据存储（market manifest 声明的运行时表）。
pub const DynamicTableStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) DynamicTableStore {
        return .{ .allocator = allocator, .client = client };
    }

    pub const DynamicTableRow = struct {
        id: i64,
        module: []const u8,
        table_name: []const u8,
        title: []const u8,
        columns_json: []const u8,

        pub fn free(self: DynamicTableRow, allocator: std.mem.Allocator) void {
            allocator.free(self.module);
            allocator.free(self.table_name);
            allocator.free(self.title);
            allocator.free(self.columns_json);
        }
    };

    // 方法正文见 market/persistence.zig（DynamicTableOps）。
    const ops = @import("modules/cloud/market/persistence.zig").DynamicTableOps(@This());
    pub const register = ops.register;
    pub const list = ops.list;
    pub const getByTable = ops.getByTable;
};
