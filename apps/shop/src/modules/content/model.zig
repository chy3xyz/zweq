//! DTOs for the content slice. Field order matches side.py's dto_article dict
//! (and therefore the JSON the old shop routes emitted).

pub const Article = struct {
    id: i64,
    account_id: i64,
    title: []const u8,
    content: []const u8,
    status: i64,
    created_at: i64,
};

/// OutletDto (old host api_dto.zig).
pub const Outlet = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    address: []const u8,
    mobile: []const u8,
    status: i64,
};

/// WebhookDto (old host api_dto.zig).
pub const Webhook = struct {
    id: i64,
    account_id: i64,
    url: []const u8,
    events: []const u8,
    status: i64,
};
