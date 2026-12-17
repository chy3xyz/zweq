//! App 包（zip）相关的小工具：条目名安全校验、包元数据、SQL 迁移拆分。

const std = @import("std");

/// manifest.json 里允许的包级元数据（其余字段给 manifest_mod.parse 校验）。
pub const Meta = struct {
    slug: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "1.0.0",
    description: []const u8 = "",
    trial_days: i64 = 0,
    base_url: []const u8 = "",
    secret: []const u8 = "",
};

pub fn isValidSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 64) return false;
    for (slug) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

/// zip 条目名安全校验（防 zip-slip）：拒绝绝对路径、`..` 段、反斜杠、NUL、空名。
pub fn isSafeEntryName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '/' or name[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// 简单 SQL 拆分：按 `;` 切语句，跳过单引号/双引号字符串与 `--` 行注释里的 `;`。
/// 返回的切片指向入参（不复制）。
pub fn splitStatements(allocator: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(allocator);
    var start: usize = 0;
    var i: usize = 0;
    var in_single = false;
    var in_double = false;
    var in_line_comment = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_line_comment) {
            if (c == '\n') in_line_comment = false;
            continue;
        }
        if (in_single) {
            if (c == '\'') {
                if (i + 1 < text.len and text[i + 1] == '\'') {
                    i += 1;
                } else in_single = false;
            }
            continue;
        }
        if (in_double) {
            if (c == '"') {
                if (i + 1 < text.len and text[i + 1] == '"') {
                    i += 1;
                } else in_double = false;
            }
            continue;
        }
        if (c == '\'') {
            in_single = true;
            continue;
        }
        if (c == '"') {
            in_double = true;
            continue;
        }
        if (c == '-' and i + 1 < text.len and text[i + 1] == '-') {
            in_line_comment = true;
            i += 1;
            continue;
        }
        if (c == ';') {
            const stmt = std.mem.trim(u8, text[start..i], " \t\r\n");
            if (stmt.len > 0) try out.append(allocator, stmt);
            start = i + 1;
        }
    }
    const tail = std.mem.trim(u8, text[start..], " \t\r\n");
    if (tail.len > 0) try out.append(allocator, tail);
    return out.toOwnedSlice(allocator);
}
