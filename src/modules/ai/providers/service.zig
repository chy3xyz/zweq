//! providers 子域服务 — key 加密、Provider 解析与连通性检查（拆分自原 AiService，正文逐字搬运）。

const std = @import("std");
const ai = @import("zmodu").ai;

const host = @import("../../../ai_service.zig");
const AiService = host.AiService;
const ResolvedProvider = host.ResolvedProvider;

const KeyLen = 32;
const NonceLen = 12;
const TagLen = 16;

/// AES-256-GCM over the key secret's SHA-256 digest. Output layout:
/// `nonce || tag || ciphertext` (base64). Returns error.MissingKeySecret
/// when no master key is configured.
pub fn encryptKeys(self: *AiService, allocator: std.mem.Allocator, plain: []const u8) ![]u8 {
    if (self.cfg.key_secret.len == 0) return error.MissingKeySecret;
    var key: [KeyLen]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(self.cfg.key_secret, &key, .{});

    var nonce: [NonceLen]u8 = undefined;
    try std.Io.randomSecure(self.io, &nonce);
    const tag_len = TagLen;
    const raw_len = NonceLen + tag_len + plain.len;
    const raw = try allocator.alloc(u8, raw_len);
    errdefer allocator.free(raw);
    std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(raw[NonceLen + tag_len ..], raw[NonceLen..][0..tag_len], plain, "", nonce, key);
    @memcpy(raw[0..NonceLen], &nonce);

    const b64 = std.base64.standard.Encoder.calcSize(raw.len);
    const out = try allocator.alloc(u8, b64);
    defer allocator.free(raw);
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

/// Reverse of `encryptKeys`. Returns error.AuthenticationFailed on
/// tampering/wrong secret, error.MissingKeySecret when no master key set.
pub fn decryptKeys(self: *AiService, allocator: std.mem.Allocator, cipher_b64: []const u8) ![]u8 {
    if (self.cfg.key_secret.len == 0) return error.MissingKeySecret;
    var key: [KeyLen]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(self.cfg.key_secret, &key, .{});

    const raw_len = std.base64.standard.Decoder.calcSizeForSlice(cipher_b64) catch return error.InvalidCipher;
    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);
    _ = std.base64.standard.Decoder.decode(raw, cipher_b64) catch return error.InvalidCipher;
    if (raw.len < NonceLen + TagLen) return error.InvalidCipher;

    const nonce: [NonceLen]u8 = raw[0..NonceLen].*;
    const tag: [TagLen]u8 = raw[NonceLen..][0..TagLen].*;
    const out = try allocator.alloc(u8, raw.len - NonceLen - TagLen);
    errdefer allocator.free(out);
    std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(out, raw[NonceLen + TagLen ..], tag, "", nonce, key) catch return error.AuthenticationFailed;
    return out;
}

// ── Provider resolution ────────────────────────────────────────────────

/// Resolve the first enabled provider + decrypt its first key. Caller
/// owns `keys_json` (the decrypted JSON array) and must free it after the
/// provider is used; `endpoint`/`model` borrow from `row` (caller-owned).
pub fn resolveProvider(self: *AiService, allocator: std.mem.Allocator) !?ResolvedProvider {
    // 列表整体由 store 分配器（进程 gpa）分配，必须用拥有者释放；`allocator` 是
    // 调用方传进来的请求 arena，`free` 在 Zig 0.17 下是 no-op → 整列表静默泄漏。
    const store_alloc = self.store.allocator;
    const list = try self.store.listProviders(1, 100);
    // 选中行的所有权在本函数内**转移**给调用方：它从 `list.items` 里被拷出来，
    // 若不把它从下方释放里排除，就会与调用方的 `row.free` 构成双重释放（过去两侧
    // 都是 arena，所以既不崩也不释放）。`transfer` 为 null 时（无可用 provider）
    // 整列表照常释放。
    var transfer: ?usize = null;
    defer {
        for (list.items, 0..) |r, i| {
            if (transfer != null and transfer.? == i) continue;
            r.free(store_alloc);
        }
        store_alloc.free(list.items);
    }
    var chosen: ?usize = null;
    for (list.items, 0..) |r, i| {
        if (r.enabled) {
            chosen = i;
            break;
        }
    }
    const idx = chosen orelse return null;
    transfer = idx;
    const row = list.items[idx];
    errdefer row.free(store_alloc);

    const keys_json = try self.decryptKeys(allocator, row.api_keys_encrypted);
    errdefer allocator.free(keys_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, keys_json, .{});
    defer parsed.deinit();
    const keys_arr = parsed.value.array.items;
    if (keys_arr.len == 0) return error.EmptyApiKeys;

    var model: []const u8 = "";
    var it = std.mem.splitScalar(u8, row.models, ',');
    while (it.next()) |m| {
        if (m.len > 0) {
            model = m;
            break;
        }
    }
    // Provider 的 Authorization 头需要完整的 "Bearer <key>"（OpenAI 兼容约定）。
    // 后台录入的通常是裸 key（sk-...），这里统一补前缀；已带前缀的不重复。
    const raw_key = keys_arr[0].string;
    if (raw_key.len == 0) return error.EmptyApiKeys;
    const key = if (std.mem.startsWith(u8, raw_key, "Bearer "))
        try allocator.dupe(u8, raw_key)
    else
        try std.fmt.allocPrint(allocator, "Bearer {s}", .{raw_key});
    errdefer allocator.free(key);
    return .{
        .row = row,
        .keys_json = keys_json,
        .key = key,
        .model = model,
    };
}

// ── Provider health check ──────────────────────────────────────────────

/// 向 Provider 发送一次最小 chat 请求(max_tokens=1)验证连通性。
/// 返回 "ok" 或 error(调用方转成 502 + 错误信息)。
pub fn checkProvider(self: *AiService, allocator: std.mem.Allocator, id: i64) ![]const u8 {
    const row_opt = try self.store.getProvider(id);
    const row = row_opt orelse return error.ProviderNotFound;
    // provider 行归 store 分配器；`allocator` 是调用方的请求 arena（free 是 no-op）。
    defer row.free(self.store.allocator);
    if (!row.enabled) return error.ProviderDisabled;
    if (row.api_keys_encrypted.len == 0) return error.EmptyApiKeys;

    const keys_json = try self.decryptKeys(allocator, row.api_keys_encrypted);
    defer allocator.free(keys_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, keys_json, .{});
    defer parsed.deinit();
    if (parsed.value.array.items.len == 0) return error.EmptyApiKeys;

    var model: []const u8 = "";
    var it = std.mem.splitScalar(u8, row.models, ',');
    while (it.next()) |m| {
        if (m.len > 0) {
            model = m;
            break;
        }
    }
    if (model.len == 0) return error.EmptyModel;

    var provider = ai.AiProvider{
        .allocator = allocator,
        .http = &self.http,
        .endpoint = row.endpoint,
        .api_key = parsed.value.array.items[0].string,
        .model = model,
    };
    var resp = provider.chat(&.{.{ .role = "user", .content = "ping" }}) catch |err| return err;
    defer provider.freeResponse(&resp);
    return "ok";
}
