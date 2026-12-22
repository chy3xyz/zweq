//! Modulith 边界体检（zmodu 0.43.20 原生支持）：跨模块公开面 + 子域边界。
//!
//! `zmodu.modulith.verify` 是全量静态扫描：
//!   - 子域类（domain-* / undeclared-domain-dir / schema-*）→ 必须为 0（本测试硬断言）；
//!   - 其余（shared-private-file / module-private-file）是 zmodu 0.43.20 新增的
//!     跨模块公开面体检，当前仓库存量登记在这里的 baseline（只允许往下走）：
//!     见 docs/MODULITH.md §6。每修一条改小 baseline；不允许它变大。
//!
//! `zig build test` 即运行本测试；CI 同跑。

const std = @import("std");
const zmodu = @import("zmodu");

/// zmodu 0.43.20「跨模块公开面」体检的已知存量（shared/moudle private）。
/// 2026-12-22 适配时：166（shared-private-file 111 + module-private-file 55）。
const known_other_blocking: usize = 166;

fn isSubdomainKind(kind: []const u8) bool {
    return std.mem.startsWith(u8, kind, "domain-") or
        std.mem.startsWith(u8, kind, "schema-") or
        std.mem.eql(u8, kind, "undeclared-domain-dir");
}

test "modulith: zmodu.modulith.verify — subdomain boundaries clean (native Module.domains)" {
    const allocator = std.testing.allocator;
    var report = try zmodu.modulith.verify(std.testing.io, allocator, .{ .root = "." });
    defer report.deinit(allocator);

    try std.testing.expect(report.modules.len > 0);

    var subdomain_findings: usize = 0;
    var other_blocking: usize = 0;
    for (report.findings) |f| {
        if (!f.blocking) continue;
        if (isSubdomainKind(f.kind)) {
            subdomain_findings += 1;
            std.debug.print("modulith subdomain finding: {s} {s} -> {s}: {s}\n", .{ f.kind, f.file, f.target, f.message });
        } else {
            other_blocking += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), subdomain_findings);
    try std.testing.expect(other_blocking <= known_other_blocking);
    std.debug.print("modulith: {d} modules, subdomain findings=0, known other blocking={d}\n", .{ report.modules.len, other_blocking });
}
