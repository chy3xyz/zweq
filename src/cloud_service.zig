//! cloud 服务内核（composition root）—— `CloudService` 宿主与共享类型。
//!
//! zmodu 0.43.21：子域（license / market）不能 import 组合层，所以宿主
//! `CloudService` 放在 src/ 顶层（zmodu composition root）；方法按子域分在
//! <domain>/service.zig，此处按原名桥接。原 `cloud/service.zig` 保留为
//! re-export 门面，`cloud.service.*` 对外引用面不变。

const std = @import("std");
const zigmodu = @import("zmodu");
const zwechat = @import("zwechat");
const zent = @import("zent");
const persist = @import("cloud_persistence.zig");

pub const LicenseRow = persist.LicenseRow;
pub const LicenseListResult = persist.LicenseListResult;
pub const MarketPackageRow = persist.MarketPackageRow;
pub const MarketListResult = persist.MarketListResult;

pub const CloudError = error{
    InvalidName,
    InvalidUrl,
    InvalidDays,
    InvalidLicense,
    LicenseExpired,
    ChecksumMismatch,
    DownloadFailed,
    NotFound,
    RemoteUnavailable,
    /// 安装投递后台 worker 后等待结果超时（前端要求的同步语义下的独立超时）。
    RemoteTimeout,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

const parts_license = @import("modules/cloud/license/service.zig");
const parts_market = @import("modules/cloud/market/service.zig");

pub const CloudService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.CloudStore,
    module_svc: *parts_market.ModuleService,
    /// 远端 zweq-cloud 服务 base url（`http://host:port/api/v1`）。
    /// 空 = 本地模式（授权码/市场走本地 DB）。
    remote_base_url: []const u8,
    /// 可选 transport 注入（测试用）；null 时用真实 std.http.Client。
    http_transport: ?zwechat.util.http.HttpClient.Transport = null,
    http_transport_ctx: ?*anyopaque = null,
    /// 站点授权码（站点设置 `cloud_license_key`；由 main 启动时注入）。
    site_license_key: []const u8 = "",
    /// 授权状态（原子）。本地模式恒 true；远端模式由后台 monitor 校验后
    /// 更新，失败/过期/未配置授权码 → false（fail-closed 锁功能）。
    license_valid: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// 最近一次云端授权校验时间戳（0 = 尚未校验）。
    license_checked_at: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// 最后一次「成功」校验时间戳（0 = 从未成功）。宽限期据此计算。
    last_success_at: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// 宽限天数：校验失败/云端抖动时，若曾成功授权且在宽限期内，仍放行。
    /// 0 = 无宽限（严格 fail-closed）。
    grace_days: i64 = 7,
    /// 原始 SQL 执行器（执行市场包 manifest 里的迁移 SQL）。null = 不可执行迁移。
    driver: ?zent.sql_driver.Driver = null,
    /// 动态表元数据存储（manifest tables 注册 + 通用查询）。null = 不可用。
    dyn_table_store: ?*persist.DynamicTableStore = null,
    /// 远端云服务后台 worker：zwechat client 是同步阻塞实现，远端下载/同步
    /// 统一投递到这里在专用线程执行，不占 io 线程。懒启动（首次投递时
    /// spawn），deinit 时 join。
    worker: parts_market.RemoteWorker = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.CloudStore, module_svc: *parts_market.ModuleService, remote_base_url: []const u8) CloudService {
        return .{ .allocator = allocator, .io = io, .store = store, .module_svc = module_svc, .remote_base_url = remote_base_url };
    }

    /// 注入 SQL 执行器（main 装配时从 store_env 取 asDriver()）。
    pub fn setDriver(self: *CloudService, d: zent.sql_driver.Driver) void {
        self.driver = d;
    }

    /// 注入动态表元数据存储。
    pub fn setDynamicTableStore(self: *CloudService, s: *persist.DynamicTableStore) void {
        self.dyn_table_store = s;
    }

    /// 释放内部持有的字符串（site_license_key）并停止远端 worker。测试/
    /// 短生命周期用；main 中进程级存活可不调用。
    pub fn deinit(self: *CloudService) void {
        if (self.site_license_key.len > 0) self.allocator.free(self.site_license_key);
        self.stopRemoteWorker();
    }

    /// 是否启用远端云服务（zweq-cloud）模式。
    pub fn isRemote(self: *const CloudService) bool {
        return self.remote_base_url.len > 0;
    }

    pub fn now(self: *CloudService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    /// 新建（可选注入 transport 的）zwechat HTTP client；caller deinit。
    pub fn newRemoteClient(self: *CloudService) zwechat.util.http.HttpClient {
        var c = zwechat.util.http.HttpClient.init(self.allocator);
        if (self.http_transport) |t| c.setTransport(t, self.http_transport_ctx);
        return c;
    }

    // ── 方法按子域分文件（正文见 license|market/service.zig），此处按原名桥接 ──

    // license
    pub const isLicensed = parts_license.isLicensed;
    pub const setGraceDays = parts_license.setGraceDays;
    pub const setSiteLicenseKey = parts_license.setSiteLicenseKey;
    pub const checkSiteLicense = parts_license.checkSiteLicense;
    pub const generateLicense = parts_license.generateLicense;
    pub const verifyLicense = parts_license.verifyLicense;
    pub const listLicenses = parts_license.listLicenses;
    pub const revokeLicense = parts_license.revokeLicense;
    pub const verifyLicenseRemote = parts_license.verifyLicenseRemote;

    // market
    pub const listMarket = parts_market.listMarket;
    pub const publishPackage = parts_market.publishPackage;
    pub const verifyChecksum = parts_market.verifyChecksum;
    pub const safeArtifactComponent = parts_market.safeArtifactComponent;
    pub const installPackage = parts_market.installPackage;
    pub const Manifest = parts_market.Manifest;
    pub const ManifestTable = parts_market.ManifestTable;
    pub const listDynamicTables = parts_market.listDynamicTables;
    pub const DynamicRows = parts_market.DynamicRows;
    pub const queryDynamicTable = parts_market.queryDynamicTable;
    pub const validateMigrationSql = parts_market.validateMigrationSql;
    pub const syncMarketRemote = parts_market.syncMarketRemote;
    pub const install_remote_wait_ms: i64 = parts_market.install_remote_wait_ms;
    pub const syncMarketRemoteAsync = parts_market.syncMarketRemoteAsync;
    pub const installPackageRemote = parts_market.installPackageRemote;
    pub const freeRemoteJob = parts_market.freeRemoteJob;
    pub const newRemoteJob = parts_market.newRemoteJob;
    pub const abandonRemoteJob = parts_market.abandonRemoteJob;
    pub const enqueueRemote = parts_market.enqueueRemote;
    pub const ensureRemoteWorker = parts_market.ensureRemoteWorker;
    pub const stopRemoteWorker = parts_market.stopRemoteWorker;
};

/// 远端 JSON 字段读取（license / market 共用）。非 object 时返回 null。
pub fn objField(v: std.json.Value, key: []const u8) ?std.json.Value {
    return v.object.get(key);
}

pub fn objString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const field = v.object.get(key) orelse return null;
    return switch (field) {
        .string => |s| s,
        else => null,
    };
}

pub fn objBool(v: std.json.Value, key: []const u8) ?bool {
    const field = v.object.get(key) orelse return null;
    return switch (field) {
        .bool => |b| b,
        else => null,
    };
}
