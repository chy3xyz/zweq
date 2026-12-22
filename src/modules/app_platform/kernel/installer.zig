//! App 包（zip）安装/升级：上传 zip → 校验 → 解压到 <root>/<slug>/ →
//! 跑 migrations/*.sql → 写 App 行（install_state: installing → installed | failed）。

const std = @import("std");
const manifest_mod = @import("manifest.zig");
const app_service = @import("service.zig");
const pkg = @import("package.zig");
const zent = @import("zent");

pub const Outcome = struct {
    slug: []u8,
    files: usize,
    migrations: usize,
};

/// 单个包的解压后大小上限（防 zip bomb）。
pub const max_uncompressed_bytes: u64 = 128 * 1024 * 1024;
pub const max_entries: usize = 20_000;

const Extracted = struct {
    dir: []u8,
    files: usize,
};

/// 写 zip 到 <root>/.tmp → 校验条目名（zip-slip）与大小 → 解压到 <root>/.tmp/<rand>。
fn extractPackage(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    zip_bytes: []const u8,
    now: i64,
) !Extracted {
    const cwd = std.Io.Dir.cwd();
    if (zip_bytes.len == 0) return error.EmptyPackage;

    var rid: [4]u8 = undefined;
    io.random(&rid);
    const base = try std.fmt.allocPrint(allocator, "{d}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ now, rid[0], rid[1], rid[2], rid[3] });
    defer allocator.free(base);

    const tmp_dir = try std.fmt.allocPrint(allocator, "{s}/.tmp", .{root});
    defer allocator.free(tmp_dir);
    try cwd.createDirPath(io, tmp_dir);

    const zip_path = try std.fmt.allocPrint(allocator, "{s}/{s}.zip", .{ tmp_dir, base });
    defer allocator.free(zip_path);
    const extract_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_dir, base });
    errdefer allocator.free(extract_path);

    try cwd.writeFile(io, .{ .sub_path = zip_path, .data = zip_bytes });
    defer cwd.deleteFile(io, zip_path) catch {}; // audit: ignore b10 — 临时 zip 清理是 defer best-effort，失败不影响安装结果

    // 1) 先只读中央目录：条目名安全校验（防 zip-slip）+ 大小上限（防 zip bomb）。
    var files_count: usize = 0;
    {
        var zf = try cwd.openFile(io, zip_path, .{});
        defer zf.close(io);
        var rbuf: [8192]u8 = undefined;
        var reader = zf.reader(io, &rbuf);
        var iter = std.zip.Iterator.init(&reader) catch return error.PackageBadZip;
        var nb: [std.fs.max_path_bytes]u8 = undefined;
        var total: u64 = 0;
        while (iter.next() catch return error.PackageBadZip) |entry| {
            const nm = entry.getFilename(&reader, &nb, .{}) catch return error.PackageBadZip;
            if (!pkg.isSafeEntryName(nm)) return error.PackageUnsafeEntry;
            files_count += 1;
            if (files_count > max_entries) return error.PackageTooLarge;
            total += entry.uncompressed_size;
            if (total > max_uncompressed_bytes) return error.PackageTooLarge;
        }
        if (files_count == 0) return error.PackageBadZip;
    }

    // 2) 解压到临时目录
    try cwd.createDirPath(io, extract_path);
    errdefer cwd.deleteTree(io, extract_path) catch {};
    {
        var dest = try cwd.openDir(io, extract_path, .{});
        defer dest.close(io);
        var zf = try cwd.openFile(io, zip_path, .{});
        defer zf.close(io);
        var rbuf: [8192]u8 = undefined;
        var reader = zf.reader(io, &rbuf);
        std.zip.extract(dest, &reader, .{}) catch return error.PackageBadZip;
    }

    return .{ .dir = extract_path, .files = files_count };
}

fn readManifest(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    var dest = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return error.PackageNoManifest;
    defer dest.close(io);
    return dest.readFileAlloc(io, "manifest.json", allocator, .limited(1024 * 1024)) catch return error.PackageNoManifest;
}

pub fn install(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *app_service.AppsStore,
    tenant_id: i64,
    root: []const u8,
    data_dir: []const u8,
    zip_bytes: []const u8,
    now: i64,
) !Outcome {
    const cwd = std.Io.Dir.cwd();
    const ex = try extractPackage(allocator, io, root, zip_bytes, now);
    defer {
        cwd.deleteTree(io, ex.dir) catch {}; // audit: ignore b10 — 临时解压目录清理是 defer best-effort，失败不影响安装结果
        allocator.free(ex.dir);
    }
    const files_count = ex.files;

    // 3) manifest.json
    const manifest_text = try readManifest(allocator, io, ex.dir);
    defer allocator.free(manifest_text);

    var meta = std.json.parseFromSlice(pkg.Meta, allocator, manifest_text, .{ .ignore_unknown_fields = true }) catch return error.PackageInvalidManifest;
    defer meta.deinit();
    const slug = meta.value.slug;
    if (!pkg.isValidSlug(slug)) return error.InvalidSlug;
    if (std.mem.trim(u8, meta.value.name, " \t").len == 0) return error.InvalidName;

    var mp = manifest_mod.parse(allocator, manifest_text, meta.value.slug) catch return error.PackageInvalidManifest;
    defer mp.deinit();

    if (try store.getApp(tenant_id, slug)) |row| {
        defer row.free(allocator);
        if (std.mem.eql(u8, row.install_state, "installed")) return error.AlreadyInstalled;
    }

    // 4) 挪到最终目录 <root>/<slug>（失败重试：先清旧目录）
    const final_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, slug });
    defer allocator.free(final_path);
    cwd.deleteTree(io, final_path) catch {}; // audit: ignore b10 — 重装前清理旧目录是 best-effort，写入失败会由紧随的 rename 报错
    try cwd.rename(ex.dir, cwd, final_path, io);
    errdefer cwd.deleteTree(io, final_path) catch {};
    if (mp.value.server) |srv| restoreServerCmdExecBit(io, final_path, srv.cmd);

    // 5) 写 App 行 → installing（先 disabled，装完才 active）
    _ = try store.upsertApp(
        tenant_id,
        slug,
        meta.value.name,
        meta.value.version,
        meta.value.description,
        meta.value.base_url,
        meta.value.secret,
        meta.value.trial_days,
        manifest_text,
        now,
    );
    _ = try store.setAppStatus(tenant_id, slug, "disabled", now);
    _ = try store.setInstallState(tenant_id, slug, "installing", "", now);

    // 6) 迁移：migrations/*.sql 按文件名排序执行（已执行过的跳过）
    const applied = runMigrations(allocator, io, store, tenant_id, slug, final_path, data_dir, now) catch |err| { // audit: ignore b11 — 误报：err 已用于 @errorName(err) 日志与 setInstallState
        _ = store.setInstallState(tenant_id, slug, "failed", @errorName(err), now) catch {}; // audit: ignore b10 — 迁移失败后标记状态失败是 best-effort，仍返回 InstallFailed
        std.log.err("[apps] 安装迁移失败 slug={s} err={s}", .{ slug, @errorName(err) });
        return error.InstallFailed;
    };

    _ = try store.setInstallState(tenant_id, slug, "installed", "", now);
    _ = try store.setAppStatus(tenant_id, slug, "active", now);
    reconcileModuleStates(allocator, store, tenant_id, slug, mp.value.modules);

    return .{
        .slug = try allocator.dupe(u8, slug),
        .files = files_count,
        .migrations = applied,
    };
}

/// 升级：已安装的 App（install_state=installed）重新上传新版本 zip。
/// 目录切换（旧目录 → .old-<rand> 备份）→ 只跑新增的 migrations → 更新 App 行。
/// 迁移失败 → 新目录删掉、旧目录换回、状态恢复 installed（返回 InstallFailed）。
pub fn upgrade(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *app_service.AppsStore,
    tenant_id: i64,
    root: []const u8,
    data_dir: []const u8,
    slug_expected: []const u8,
    zip_bytes: []const u8,
    now: i64,
    force: bool,
) !Outcome {
    const cwd = std.Io.Dir.cwd();
    const ex = try extractPackage(allocator, io, root, zip_bytes, now);
    defer {
        cwd.deleteTree(io, ex.dir) catch {}; // audit: ignore b10 — 临时解压目录清理是 defer best-effort，失败不影响升级结果
        allocator.free(ex.dir);
    }

    const manifest_text = try readManifest(allocator, io, ex.dir);
    defer allocator.free(manifest_text);

    var meta = std.json.parseFromSlice(pkg.Meta, allocator, manifest_text, .{ .ignore_unknown_fields = true }) catch return error.PackageInvalidManifest;
    defer meta.deinit();
    if (!pkg.isValidSlug(meta.value.slug)) return error.InvalidSlug;
    if (!std.mem.eql(u8, meta.value.slug, slug_expected)) return error.SlugMismatch;
    if (std.mem.trim(u8, meta.value.name, " \t").len == 0) return error.InvalidName;

    var mp = manifest_mod.parse(allocator, manifest_text, meta.value.slug) catch return error.PackageInvalidManifest;
    defer mp.deinit();

    const row_opt = try store.getApp(tenant_id, slug_expected);
    if (row_opt == null) return error.NotFound;
    const row = row_opt.?;
    defer row.free(allocator);
    if (!std.mem.eql(u8, row.install_state, "installed")) return error.NotInstalled;

    // 版本比较：禁止降级；同版本需 force=1 才允许重装。
    const cmp = pkg.compareVersions(meta.value.version, row.version);
    if (cmp < 0) return error.VersionDowngrade;
    if (cmp == 0 and !force) return error.SameVersion;

    const final_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, slug_expected });
    defer allocator.free(final_path);
    var rid: [4]u8 = undefined;
    io.random(&rid);
    const backup_path = try std.fmt.allocPrint(allocator, "{s}/{s}.old-{d}-{x:0>2}{x:0>2}", .{ root, slug_expected, now, rid[0], rid[1] });
    defer allocator.free(backup_path);

    var had_old = true;
    cwd.rename(final_path, cwd, backup_path, io) catch |err| switch (err) {
        error.FileNotFound => had_old = false,
        else => return err,
    };
    cwd.rename(ex.dir, cwd, final_path, io) catch |err| {
        if (had_old) cwd.rename(backup_path, cwd, final_path, io) catch {}; // audit: ignore b10 — 回滚旧目录是 best-effort，原始 rename 错误已返回
        return err;
    };

    if (mp.value.server) |srv| restoreServerCmdExecBit(io, final_path, srv.cmd);
    _ = try store.setInstallState(tenant_id, slug_expected, "installing", "", now);

    const applied = runMigrations(allocator, io, store, tenant_id, slug_expected, final_path, data_dir, now) catch |err| { // audit: ignore b11 — 误报：err 已用于 @errorName(err) 日志与 setInstallState
        // 回滚：删新目录、旧目录换回、状态恢复 installed（install_error 记下错误名）。
        cwd.deleteTree(io, final_path) catch {}; // audit: ignore b10 — 升级失败回滚时删除新目录是 best-effort（旧目录换回）
        if (had_old) cwd.rename(backup_path, cwd, final_path, io) catch {}; // audit: ignore b10 — 升级失败回滚旧目录是 best-effort，原始迁移错误已返回
        _ = store.setInstallState(tenant_id, slug_expected, "installed", @errorName(err), now) catch {}; // audit: ignore b10 — 升级失败回滚状态写入是 best-effort，仍返回 InstallFailed
        std.log.err("[apps] 升级迁移失败 slug={s} err={s}（已回滚目录）", .{ slug_expected, @errorName(err) });
        return error.InstallFailed;
    };

    _ = try store.upsertApp(
        tenant_id,
        slug_expected,
        meta.value.name,
        meta.value.version,
        meta.value.description,
        meta.value.base_url,
        meta.value.secret,
        meta.value.trial_days,
        manifest_text,
        now,
    );
    _ = try store.setInstallState(tenant_id, slug_expected, "installed", "", now);
    _ = try store.setAppStatus(tenant_id, slug_expected, "active", now);
    reconcileModuleStates(allocator, store, tenant_id, slug_expected, mp.value.modules);
    if (had_old) cwd.deleteTree(io, backup_path) catch {}; // audit: ignore b10 — 升级成功后清理旧备份目录是 best-effort

    return .{
        .slug = try allocator.dupe(u8, slug_expected),
        .files = ex.files,
        .migrations = applied,
    };
}

/// 安装 / 升级后 reconcile：删掉 manifest 已不存在的 module 的 AppModuleState 行
/// （新 module 无行 = 默认启用；已 disabled 的保留）。
fn reconcileModuleStates(allocator: std.mem.Allocator, store: *app_service.AppsStore, tenant_id: i64, slug: []const u8, modules: []const manifest_mod.Module) void {
    const names = store.listModuleStateNames(tenant_id, slug) catch return;
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (names) |name| {
        var keep = false;
        for (modules) |m| {
            if (std.mem.eql(u8, m.name, name)) {
                keep = true;
                break;
            }
        }
        if (!keep) store.deleteModuleState(tenant_id, slug, name) catch {}; // audit: ignore b10 — reconcile 清理陈旧 module 状态是 best-effort，失败不影响安装结果
    }
}

fn runMigrations(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *app_service.AppsStore,
    tenant_id: i64,
    slug: []const u8,
    app_dir: []const u8,
    data_dir: []const u8,
    now: i64,
) !usize {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, app_dir, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var migdir = dir.openDir(io, "migrations", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer migdir.close(io);

    var names = std.ArrayList([]u8).empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var it = migdir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file) {
            if (!std.mem.endsWith(u8, entry.name, ".sql")) continue;
            const name_copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name_copy);
            try names.append(allocator, name_copy);
        } else if (entry.kind == .directory) {
            // migrations/<module>/*.sql —— 归属该 module（module 列记目录名）。
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            var sub = migdir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            var sit = sub.iterate();
            while (try sit.next(io)) |se| {
                if (se.kind != .file) continue;
                if (!std.mem.endsWith(u8, se.name, ".sql")) continue;
                try names.append(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ entry.name, se.name }));
            }
        }
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    if (names.items.len == 0) return 0;

    // App 数据面：每个 App 一个独立 SQLite 文件 <data_dir>/<slug>.db，
    // 不再把 App 的迁移 execRaw 到宿主 DB（app 碰不到宿主表）。
    if (data_dir.len == 0) return error.AppDataDirMissing;
    cwd.createDirPath(io, data_dir) catch |err| {
        std.log.err("[apps] 建 App 数据目录失败 dir={s} err={s}", .{ data_dir, @errorName(err) });
        return err;
    };
    const db_path = try std.fmt.allocPrint(allocator, "{s}/{s}.db", .{ data_dir, slug });
    defer allocator.free(db_path);
    var appdb = zent.sql_sqlite.SQLiteDriver.open(allocator, db_path) catch |err| {
        std.log.err("[apps] 打开 App 数据库失败 path={s} err={s}", .{ db_path, @errorName(err) });
        return err;
    };
    defer appdb.close();
    _ = appdb.exec("PRAGMA journal_mode=WAL;", &.{}) catch {}; // audit: ignore b10 — WAL pragma 是 best-effort 调优，失败仍可用默认 journal 模式

    var applied: usize = 0;
    for (names.items) |name| {
        if (try store.isMigrationApplied(tenant_id, slug, name)) continue;
        const module_name: []const u8 = if (std.mem.indexOfScalar(u8, name, '/')) |slash| name[0..slash] else "";
        const sql_text = try migdir.readFileAlloc(io, name, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(sql_text);
        const stmts = try pkg.splitStatements(allocator, sql_text);
        defer allocator.free(stmts);
        if (stmts.len == 0) continue;
        for (stmts) |st| {
            _ = appdb.exec(st, &.{}) catch |err| {
                std.log.err("[apps] migration SQL 失败 slug={s} file={s} err={s}", .{ slug, name, @errorName(err) });
                return err;
            };
        }
        _ = try store.recordMigration(tenant_id, slug, name, module_name, now);
        applied += 1;
    }
    return applied;
}

/// 市场上架者上传的安装包：存到 <root>/.market/<slug>.zip。
pub fn saveMarketPackage(allocator: std.mem.Allocator, io: std.Io, root: []const u8, slug: []const u8, zip_bytes: []const u8) !void {
    if (zip_bytes.len == 0) return error.EmptyPackage;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fmt.allocPrint(allocator, "{s}/.market", .{root});
    defer allocator.free(dir);
    try cwd.createDirPath(io, dir);
    const p = try std.fmt.allocPrint(allocator, "{s}/{s}.zip", .{ dir, slug });
    defer allocator.free(p);
    try cwd.writeFile(io, .{ .sub_path = p, .data = zip_bytes });
}

/// 读市场上该 slug 的安装包；没有 → PackageNotFound。
pub fn loadMarketPackage(allocator: std.mem.Allocator, io: std.Io, root: []const u8, slug: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const p = try std.fmt.allocPrint(allocator, "{s}/.market/{s}.zip", .{ root, slug });
    defer allocator.free(p);
    return cwd.readFileAlloc(io, p, allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.PackageNotFound,
        else => return err,
    };
}

/// std.zip.extract 不保留 unix 执行位（zip 里 755 → 解出来 644），所以 server.cmd 指向的
/// App 目录内的可执行文件要补 chmod +x。只处理 App 目录内的绝对路径（防越界 chmod）。
fn restoreServerCmdExecBit(io: std.Io, app_dir: []const u8, cmd: []const u8) void {
    const trimmed = std.mem.trim(u8, cmd, " \t");
    const end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    const prog = trimmed[0..end];
    if (prog.len == 0 or prog[0] != '/') return;
    if (!std.mem.startsWith(u8, prog, app_dir)) return;
    if (std.mem.indexOf(u8, prog[app_dir.len..], "..") != null) return;
    const cwd = std.Io.Dir.cwd();
    var f = cwd.openFile(io, prog, .{}) catch return;
    defer f.close(io);
    const st = f.stat(io) catch return;
    if (st.kind != .file) return;
    const mode = st.permissions.toMode();
    if (mode & 0o111 != 0) return;
    f.setPermissions(io, .fromMode(mode | 0o111)) catch |err| {
        std.log.warn("[apps] 恢复 server.cmd 可执行位失败 path={s} err={s}", .{ prog, @errorName(err) });
    };
}
