//! Service layer for the user domain — validation, password hashing,
//! JWT issue, password-reset token lifecycle. No HTTP/SQL leakage.

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");

/// 跨模块公开面（zmodu Module.public）：其他模块只借用 Store 的**类型**（DI 字段），
/// 不直接调 persistence；查询/写仍走本模块的 service 方法。
pub const UserStore = persist.UserStore;
const db_mod = @import("../../db.zig");

pub const UserRow = persist.UserRow;

pub const CreateError = error{
    InvalidName,
    InvalidEmail,
    InvalidPassword,
    EmailTaken,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

/// zigmodu 0.33.4 起 `verifyPassword` 返回错误联合：`OutOfMemory` 与
/// `MalformedStoredHash` 都是"我们这侧出错"，必须上抛让 API 层答 500，不能
/// 折成"口令不匹配"（401）——那会让失败登录计数说谎（上游的 Breaking 口径）。
/// 返回 false 才是"口令确实不对"，由调用点映射成本地 invalid 错误。
fn verifyPasswordChecked(
    sec: *zigmodu.security.AppSecurity,
    input: []const u8,
    stored: []const u8,
) error{ OutOfMemory, MalformedStoredHash }!bool {
    return sec.module.verifyPassword(input, stored) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedStoredHash => {
            std.log.err("[user] stored password/token hash not decodable (data corruption)", .{});
            return error.MalformedStoredHash;
        },
    };
}

pub const LoginError = error{
    InvalidCredentials,
    OutOfMemory,
    MalformedStoredHash,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
    Unexpected,
};

pub const ResetTokenError = error{
    InvalidToken,
    TokenExpired,
    InvalidPassword,
    OutOfMemory,
    MalformedStoredHash,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
    Unexpected,
};

pub const VerificationError = error{
    InvalidToken,
    TokenExpired,
    OutOfMemory,
    MalformedStoredHash,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
    Unexpected,
};

pub const ChangePasswordError = error{
    InvalidCredentials,
    InvalidPassword,
    OutOfMemory,
    MalformedStoredHash,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
    Unexpected,
};

/// Raw reset token plus the owning user id (for the reset link).
pub const PasswordResetInfo = struct {
    user_id: i64,
    raw: []const u8,
};

/// Raw email-verification token plus the owning user id (for the link).
pub const VerificationInfo = struct {
    user_id: i64,
    raw: []const u8,
};

/// A signed-in identity: user row plus a fresh JWT.
///
/// 两个字段的拥有者**不同**：`row` 由 `UserStore`（进程 gpa）分配，`token` 由
/// 安全模块（`sec.module`，签发方）分配。不要用单一 allocator 释放——今天两者
/// 恰好是同一个 gpa 所以不崩，注入一旦分歧就是非法释放。统一走
/// `UserService.freeSession`，它按各自拥有者释放。
pub const Session = struct {
    row: UserRow,
    token: []const u8,
};

pub const UserService = struct {
    store: *persist.UserStore,
    sec: *zigmodu.security.AppSecurity,
    io: std.Io,
    password_token_expiration_seconds: i64,
    verification_token_expiration_seconds: i64,

    pub fn init(
        store: *persist.UserStore,
        sec: *zigmodu.security.AppSecurity,
        io: std.Io,
        password_token_expiration_seconds: i64,
        verification_token_expiration_seconds: i64,
    ) UserService {
        return .{
            .store = store,
            .sec = sec,
            .io = io,
            .password_token_expiration_seconds = password_token_expiration_seconds,
            .verification_token_expiration_seconds = verification_token_expiration_seconds,
        };
    }

    fn normalizeEmail(allocator: std.mem.Allocator, email: []const u8) ![]const u8 {
        return std.ascii.allocLowerString(allocator, email);
    }

    fn validateEmail(email: []const u8) bool {
        if (email.len == 0) return false;
        return std.mem.indexOfScalar(u8, email, '@') != null;
    }

    /// Register a new user. Password must be at least 8 chars. On success a
    /// session JWT is issued (roles derived from `admin`).
    pub fn register(
        self: *UserService,
        allocator: std.mem.Allocator,
        name: []const u8,
        email: []const u8,
        password: []const u8,
        admin: bool,
        tenant_id: i64,
    ) CreateError!Session {
        const trimmed_name = std.mem.trim(u8, name, " \t");
        if (trimmed_name.len == 0) return error.InvalidName;
        if (!validateEmail(email)) return error.InvalidEmail;
        if (password.len < 8) return error.InvalidPassword;

        const norm_email = normalizeEmail(allocator, email) catch return error.InvalidEmail;
        defer allocator.free(norm_email);

        if (self.store.getUserByEmail(norm_email) catch return error.EmailTaken) |existing| {
            existing.free(self.store.allocator);
            return error.EmailTaken;
        }

        const hash = self.sec.module.hashPassword(password) catch return error.InvalidPassword;
        defer self.sec.module.allocator.free(hash);

        const now = zigmodu.time.wallClockSeconds(self.io);
        // A prior `getUserByEmail` guard makes a create failure most likely
        // a unique-constraint race; re-check before blaming the DB.
        _ = self.store.createUser(trimmed_name, norm_email, hash, false, admin, tenant_id, now) catch {
            if (self.store.getUserByEmail(norm_email) catch null) |existing| {
                existing.free(self.store.allocator);
                return error.EmailTaken;
            }
            return error.Unexpected;
        };

        return self.issueSession(allocator, norm_email, admin, tenant_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    /// Authenticate email+password. Returns null on wrong credentials.
    pub fn login(self: *UserService, allocator: std.mem.Allocator, email: []const u8, password: []const u8) LoginError!?Session {
        const norm_email = normalizeEmail(allocator, email) catch return error.InvalidCredentials;
        defer allocator.free(norm_email);

        // DB 故障不能伪装成「邮箱或密码错误」(401)：池饱和/连接抖动时用户会被误导去改密码，
        // 客户端也不会重试。与 token-version 守卫同口径：按分类上抛（容量→503+Retry-After、瞬时→409…）。
        const row_opt = self.store.getUserByEmail(norm_email) catch |db_err| return db_mod.toServiceError(db_err);
        const row = row_opt orelse return null;
        defer row.free(self.store.allocator);

        const hash_opt = self.store.getPasswordHashById(row.id) catch |db_err| return db_mod.toServiceError(db_err);
        const hash = hash_opt orelse return null;
        // 哈希由 UserStore 用 store 分配器 dupe，`allocator` 是调用方的请求 arena
        // （free 是 no-op）→ 必须用拥有者释放，否则每次登录泄漏一份哈希。
        defer self.store.allocator.free(hash);

        if (!try verifyPasswordChecked(self.sec, password, hash)) return null;
        return self.issueSession(allocator, row.email, row.admin, row.tenant_id) catch |err| switch (err) {
            error.InvalidCredentials => return error.InvalidCredentials,
            else => return db_mod.toServiceError(err),
        };
    }

    fn issueSession(self: *UserService, allocator: std.mem.Allocator, email: []const u8, admin: bool, tenant_id: i64) !Session {
        const row_opt = try self.store.getUserByEmail(email);
        const row = row_opt orelse return error.InvalidCredentials;
        errdefer row.free(self.store.allocator);

        const id_str = try std.fmt.allocPrint(allocator, "{d}", .{row.id});
        defer allocator.free(id_str);
        const tenant_str = try std.fmt.allocPrint(allocator, "{d}", .{tenant_id});
        defer allocator.free(tenant_str);

        const roles = if (admin) &[_][]const u8{"admin"} else &[_][]const u8{"user"};
        const token = try self.sec.module.generateTokenWithTenantAndVersion(id_str, roles, tenant_str, row.token_version);
        return .{ .row = row, .token = token };
    }

    pub fn getUserById(self: *UserService, id: i64) !?UserRow {
        return try self.store.getUserById(id);
    }

    pub fn getUserByEmail(self: *UserService, allocator: std.mem.Allocator, email: []const u8) !?UserRow {
        const norm = normalizeEmail(allocator, email) catch return null;
        defer allocator.free(norm);
        return try self.store.getUserByEmail(norm);
    }

    pub fn listUsers(self: *UserService, page: usize, page_size: usize, keyword: ?[]const u8, tenant_id: ?i64, sort_col: ?[]const u8, sort_desc: bool) !persist.UserListResult {
        return try self.store.listUsers(page, page_size, keyword, tenant_id, sort_col, sort_desc);
    }

    pub fn freeList(self: *UserService, result: *persist.UserListResult) void {
        self.store.freeList(result);
    }

    /// 释放 `Session`：`row` 归 store 分配器，`token` 归安全模块（签发方），
    /// 两者按各自拥有者释放（见 `Session` 的注释）。
    pub fn freeSession(self: *UserService, session: *Session) void {
        self.sec.module.allocator.free(session.token);
        session.row.free(self.store.allocator);
    }

    pub fn updateProfile(self: *UserService, id: i64, name: []const u8, email: []const u8) !void {
        if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidName;
        const allocator = self.store.allocator;
        const norm_email = normalizeEmail(allocator, email) catch return error.InvalidEmail;
        defer allocator.free(norm_email);
        if (!validateEmail(norm_email)) return error.InvalidEmail;
        const now = zigmodu.time.wallClockSeconds(self.io);
        try self.store.updateProfile(id, name, norm_email, now);
    }

    /// True when another user (not `id`) already holds `email`.
    pub fn emailTakenByOther(self: *UserService, allocator: std.mem.Allocator, id: i64, email: []const u8) !bool {
        const norm = normalizeEmail(allocator, email) catch return false;
        defer allocator.free(norm);
        const row_opt = try self.store.getUserByEmail(norm);
        const row = row_opt orelse return false;
        defer row.free(self.store.allocator);
        return row.id != id;
    }

    pub fn setVerified(self: *UserService, id: i64, verified: bool) !void {
        const now = zigmodu.time.wallClockSeconds(self.io);
        try self.store.setVerified(id, verified, now);
    }

    pub fn setAdmin(self: *UserService, id: i64, admin: bool) !void {
        const now = zigmodu.time.wallClockSeconds(self.io);
        try self.store.setAdmin(id, admin, now);
        // admin 会在 collectPermissionCodes 里折算成 "admin" 权限码 → 清权限缓存。
        @import("../../middleware_permission_cache.zig").invalidate();
    }

    pub fn setPassword(self: *UserService, id: i64, password: []const u8) !void {
        if (password.len < 8) return error.InvalidPassword;
        const hash = try self.sec.module.hashPassword(password);
        defer self.sec.module.allocator.free(hash);
        const now = zigmodu.time.wallClockSeconds(self.io);
        try self.store.setPasswordHash(id, hash, now);
        // 改密后旧 JWT 立即失效(凭证版本递增)。best-effort：改密已提交,失败不能
        // 上抛(resetPassword/changePassword 会把任何失败报成 InvalidPassword,与
        // 事实不符)；失败原因由 store 层记录。
        self.store.incrementTokenVersion(id, now) catch {}; // audit: ignore b10 — best-effort：改密已提交，递增凭证版本失败不能上抛（原因由 store 层记录）
    }

    pub fn deleteUser(self: *UserService, id: i64) !void {
        try self.store.deleteUser(id);
    }

    // ── Password reset tokens ──────────────────────────────────────

    /// Create a reset token for the user and return the raw token (the store
    /// keeps only its hash). Returns null if the user does not exist.
    pub fn createPasswordResetToken(self: *UserService, allocator: std.mem.Allocator, email: []const u8) !?PasswordResetInfo {
        const norm = try normalizeEmail(allocator, email);
        defer allocator.free(norm);
        const row_opt = try self.store.getUserByEmail(norm);
        const row = row_opt orelse return null;
        defer row.free(self.store.allocator);

        const raw = try randomToken(allocator, self.io, 32);
        errdefer allocator.free(raw);
        const hash = try self.sec.module.hashPassword(raw);
        defer allocator.free(hash);
        const now = zigmodu.time.wallClockSeconds(self.io);
        // Housekeeping: drop this user's stale tokens before inserting a new
        // one so the table does not grow without bound. Best-effort：清理失败
        // 不影响本次签发,过期的行由 tokens.cleanup 定时任务兜底清理。
        self.store.deleteExpiredPasswordTokens(row.id, now, self.password_token_expiration_seconds) catch {}; // audit: ignore b10 — 过期令牌清理是 best-effort，失败由 tokens.cleanup 定时任务兜底
        _ = try self.store.createPasswordToken(row.id, hash, now);
        return .{ .user_id = row.id, .raw = raw };
    }

    /// Validate a raw reset token against the user's stored (hashed) token
    /// and its age. Returns the user id on success.
    pub fn validatePasswordResetToken(self: *UserService, user_id: i64, raw_token: []const u8) ResetTokenError!void {
        const tok_opt = self.store.getLatestPasswordToken(user_id) catch |db_err| return db_mod.toServiceError(db_err);
        const tok = tok_opt orelse return error.InvalidToken;
        defer tok.free(self.store.allocator);

        const now = zigmodu.time.wallClockSeconds(self.io);
        if (now - tok.created_at > self.password_token_expiration_seconds) {
            // The token is dead — purge it (and any older siblings) now.
            // Best-effort：结果已由 TokenExpired 告知调用方,清理失败只留下一条
            // 待 tokens.cleanup 兜底删除的过期行。
            self.store.deleteTokensForUser(user_id) catch {}; // audit: ignore b10 — 已判定 TokenExpired，清理失败由 tokens.cleanup 定时任务兜底
            return error.TokenExpired;
        }
        if (!try verifyPasswordChecked(self.sec, raw_token, tok.token)) return error.InvalidToken;
    }

    /// Reset a user's password after a valid token; clears all their tokens.
    pub fn resetPassword(self: *UserService, user_id: i64, raw_token: []const u8, new_password: []const u8) ResetTokenError!void {
        if (new_password.len < 8) return error.InvalidPassword;
        try self.validatePasswordResetToken(user_id, raw_token);
        self.setPassword(user_id, new_password) catch |err| switch (err) {
            error.InvalidPassword => return error.InvalidPassword,
            else => return db_mod.toServiceError(err),
        };
        self.store.deleteTokensForUser(user_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    // ── Email verification ────────────────────────────────────────

    /// Create a verification token for the user and return the raw token
    /// (only its hash is stored). Returns null if the user does not exist.
    pub fn createEmailVerification(self: *UserService, allocator: std.mem.Allocator, user_id: i64) !?VerificationInfo {
        const row_opt = try self.store.getUserById(user_id);
        const row = row_opt orelse return null;
        defer row.free(self.store.allocator);
        if (row.verified) return null;

        const raw = try randomToken(allocator, self.io, 32);
        errdefer allocator.free(raw);
        const hash = try self.sec.module.hashPassword(raw);
        defer allocator.free(hash);
        const now = zigmodu.time.wallClockSeconds(self.io);
        // Housekeeping: drop this user's stale tokens before inserting a new
        // one. Best-effort：清理失败不影响本次签发,过期的行由 tokens.cleanup
        // 定时任务兜底清理。
        self.store.deleteExpiredEmailVerifications(user_id, now, self.verification_token_expiration_seconds) catch {}; // audit: ignore b10 — 过期验证令牌清理是 best-effort，失败由 tokens.cleanup 定时任务兜底
        _ = try self.store.createEmailVerification(user_id, hash, now);
        return .{ .user_id = user_id, .raw = raw };
    }

    /// Validate a raw verification token and mark the user verified.
    pub fn verifyEmail(self: *UserService, user_id: i64, raw_token: []const u8) VerificationError!void {
        const tok_opt = self.store.getLatestEmailVerification(user_id) catch |db_err| return db_mod.toServiceError(db_err);
        const tok = tok_opt orelse return error.InvalidToken;
        defer tok.free(self.store.allocator);

        const now = zigmodu.time.wallClockSeconds(self.io);
        if (now - tok.created_at > self.verification_token_expiration_seconds) {
            // Best-effort：结果已由 TokenExpired 告知调用方,清理失败只留下一条
            // 待 tokens.cleanup 兜底删除的过期行。
            self.store.deleteEmailVerificationsForUser(user_id) catch {}; // audit: ignore b10 — 已判定 TokenExpired，清理失败由 tokens.cleanup 定时任务兜底
            return error.TokenExpired;
        }
        if (!try verifyPasswordChecked(self.sec, raw_token, tok.token)) return error.InvalidToken;

        self.setVerified(user_id, true) catch |db_err| return db_mod.toServiceError(db_err);
        // Best-effort：邮箱已置为已验证,这里只是清理已消费的令牌；删除失败时残留
        // 行会在过期后由 tokens.cleanup 兜底清理(再次验证成功也会重试删除)。
        self.store.deleteEmailVerificationsForUser(user_id) catch {}; // audit: ignore b10 — 邮箱已验证，已消费令牌删除失败由 tokens.cleanup 兜底清理
    }

    /// Self-service password change: verify the current password, then set
    /// the new one.
    pub fn changePassword(self: *UserService, id: i64, old_password: []const u8, new_password: []const u8) ChangePasswordError!void {
        if (new_password.len < 8) return error.InvalidPassword;
        const hash_opt = self.store.getPasswordHashById(id) catch |db_err| return db_mod.toServiceError(db_err);
        const hash = hash_opt orelse return error.InvalidCredentials;
        defer self.sec.module.allocator.free(hash);
        if (!try verifyPasswordChecked(self.sec, old_password, hash)) return error.InvalidCredentials;
        self.setPassword(id, new_password) catch |err| switch (err) {
            error.InvalidPassword => return error.InvalidPassword,
            else => return db_mod.toServiceError(err),
        };
    }
};

/// Random hex token (cryptographically secure).
///
/// Entropy is drawn from the OS (`/dev/urandom`) rather than a seeded
/// CSPRNG, so two processes can never generate the same token stream.
fn randomToken(allocator: std.mem.Allocator, io: std.Io, nbytes: usize) ![]const u8 {
    var buf: [64]u8 = undefined;
    if (nbytes > buf.len) return error.BufferTooSmall;
    try fillFromSystemEntropy(io, buf[0..nbytes]);
    return hexEncode(allocator, buf[0..nbytes]);
}

/// Fill `buf` with bytes from the operating system CSPRNG.
fn fillFromSystemEntropy(io: std.Io, buf: []u8) !void {
    var file = try std.Io.Dir.cwd().openFile(io, "/dev/urandom", .{});
    errdefer file.close(io);
    const read = try file.readPositionalAll(io, buf, 0);
    if (read != buf.len) return error.Unexpected;
}

fn hexEncode(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const hex_chars = "0123456789abcdef";
    const out = try allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0xf];
    }
    return out;
}
