//! SQLite access via zent's SQLiteDriver (same driver the main repo links).
//! One connection per request, mirroring side.py's `_db()`: open, run queries,
//! close. Each driver carries its own recursive mutex, so separate requests
//! never share connection state.

const std = @import("std");
const zent = @import("zent");

pub const Sqlite = zent.sql_sqlite.SQLiteDriver;
pub const Value = zent.sql.Value;
pub const Row = zent.sql_driver.Row;

pub const missing_path_message = "ZWEQ_APP_DB 未设置（app 数据面未注入）";

pub fn open(allocator: std.mem.Allocator, path: []const u8) !Sqlite {
    return zent.sql_sqlite.SQLiteDriver.open(allocator, path);
}

pub fn intOr(row: Row, index: usize, default: i64) i64 {
    return row.getInt(index) orelse default;
}

pub fn textOr(row: Row, index: usize, default: []const u8) []const u8 {
    return row.getText(index) orelse default;
}

/// SQLite columns `price` / `original_price` are TEXT; Python's `as_int` does
/// `int("12")` -> 12 and `int("12.50")` -> 0. Parse the text rather than
/// letting the driver coerce (zent's strict numeric text mode returns null
/// for a TEXT column read as int).
pub fn textInt(row: Row, index: usize) i64 {
    const s = row.getText(index) orelse return 0;
    return std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\n\r\x0b\x0c"), 10) catch 0;
}

/// Duplicate a text column out of the borrowed row buffer.
pub fn textDup(allocator: std.mem.Allocator, row: Row, index: usize) ![]const u8 {
    return allocator.dupe(u8, row.getText(index) orelse "");
}
