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
