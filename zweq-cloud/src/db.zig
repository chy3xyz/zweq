//! DB store lifecycle: open driver (sqlite | postgres) → migrate schema →
//! make zent client. Same pattern as zweq's db.zig (RAII StoreEnv).

const std = @import("std");
const zent = @import("zent");

pub const DriverKind = enum { sqlite, postgres };

/// zent 的错误六分类（BEST_PRACTICES「From an error to a status code」）：
/// `.capacity` / `.transient` / `.constraint` / `.statement` / `.client` / `.bug`。
pub const ErrorClass = zent.sql_driver.Class;

/// 原始六分类（zent 口径）。
pub fn classifyDbError(err: anyerror) ErrorClass {
    return zent.sql_driver.classify(err);
}

/// **生效分类**。zent 0.99.3 起 `.constraint`（约束冲突 → 4xx）与 `.statement`
/// （`ExecFailed` / `QueryFailed` / `ParamCountMismatch` → 500）已从 `.client` 拆出，
/// 本仓 0.99.2 期间在这层自己做的「提回 `.bug`」就是上游 zent#11 的修法，现在直通；
/// 保留函数名是为了 `db_error` 与测试的调用面稳定。（与主站同口径。）
pub fn httpClass(err: anyerror) ErrorClass {
    return zent.sql_driver.classify(err);
}

/// 服务层抹错时的**保类**映射：按生效分类压成 4 个应用层错误名，分类不丢
/// （否则 handler 只看到 `error.Unexpected`，503 / 409 / 4xx 全部失效）。
pub const ServiceError = error{ ServiceUnavailable, Conflict, InvalidRequest, Unexpected };

pub fn toServiceError(err: anyerror) ServiceError {
    const mapped: ServiceError = switch (httpClass(err)) {
        .capacity => error.ServiceUnavailable,
        .transient => error.Conflict,
        // 约束冲突与查不到：调用方改得了（4xx 家族）。
        .constraint, .client => error.InvalidRequest,
        // 语句级失败与驱动缺陷 / 未知错误：500。
        .statement, .bug => error.Unexpected,
    };
    std.log.debug("[db] {s} → {s}", .{ @errorName(err), @errorName(mapped) });
    return mapped;
}

pub fn StoreEnv(comptime ClientInfos: anytype, comptime MigrateGroups: anytype) type {
    return struct {
        allocator: std.mem.Allocator,
        kind: DriverKind,
        sqlite: ?*zent.sql_sqlite.SQLiteDriver = null,
        pg: ?*zent.sql_postgres.PostgresDriver = null,
        client: zent.codegen.client.Client(ClientInfos),

        const Self = @This();

        pub fn open(allocator: std.mem.Allocator, kind: DriverKind, dsn: []const u8) !Self {
            var self: Self = .{ .allocator = allocator, .kind = kind, .client = undefined };
            switch (kind) {
                .sqlite => {
                    const driver = try allocator.create(zent.sql_sqlite.SQLiteDriver);
                    errdefer allocator.destroy(driver);
                    driver.* = try zent.sql_sqlite.SQLiteDriver.open(allocator, dsn);
                    errdefer driver.close();
                    inline for (MigrateGroups) |gi| {
                        try zent.sql_schema.migrateSchema(allocator, driver.asDriver(), gi);
                    }
                    self.sqlite = driver;
                    self.client = zent.codegen.client.makeClient(ClientInfos, allocator, driver.asDriver());
                },
                .postgres => {
                    const driver = try allocator.create(zent.sql_postgres.PostgresDriver);
                    errdefer allocator.destroy(driver);
                    driver.* = try zent.sql_postgres.PostgresDriver.connect(allocator, dsn);
                    errdefer driver.close();
                    const d = driver.asDriver();
                    _ = try d.exec("SELECT pg_advisory_lock(1515040594)", &.{});
                    errdefer _ = d.exec("SELECT pg_advisory_unlock(1515040594)", &.{}) catch {};
                    inline for (MigrateGroups) |gi| {
                        try zent.sql_schema.migrateSchema(allocator, d, gi);
                    }
                    _ = try d.exec("SELECT pg_advisory_unlock(1515040594)", &.{});
                    self.pg = driver;
                    self.client = zent.codegen.client.makeClient(ClientInfos, allocator, d);
                },
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            switch (self.kind) {
                .sqlite => {
                    if (self.sqlite) |d| {
                        d.close();
                        self.allocator.destroy(d);
                    }
                },
                .postgres => {
                    if (self.pg) |d| {
                        d.close();
                        self.allocator.destroy(d);
                    }
                },
            }
            self.* = undefined;
        }
    };
}
