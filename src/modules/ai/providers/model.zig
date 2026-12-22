//! providers 子域模型 — AiProvider schema 与行/列表类型（拆分自原 ai/model.zig、ai/persistence.zig）。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const Schema = zent.core.schema.Schema;

/// OpenAI-compatible provider configuration (admin-managed; keys encrypted).
pub const AiProvider = Schema("AiProvider", .{
    .fields = &.{
        field.String("name").Unique(),
        field.String("endpoint"),
        field.String("api_keys_encrypted").Default(""),
        field.String("models").Default(""),
        field.String("fallback_providers").Default(""),
        field.Bool("enabled").Default(true),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ProviderRow = struct {
    id: i64,
    name: []const u8,
    endpoint: []const u8,
    api_keys_encrypted: []const u8,
    models: []const u8,
    fallback_providers: []const u8,
    enabled: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: ProviderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.endpoint);
        allocator.free(self.api_keys_encrypted);
        allocator.free(self.models);
        allocator.free(self.fallback_providers);
    }
};

pub const ProviderListResult = struct {
    items: []ProviderRow,
    total: i64,
    pub fn free(self: *ProviderListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

/// resolveProvider 的解析结果：row 归 store 分配器，keys_json/key 归调用方 allocator。
pub const ResolvedProvider = struct {
    row: ProviderRow,
    keys_json: []u8,
    key: []const u8,
    model: []const u8,
};
