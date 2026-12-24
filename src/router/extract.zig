//! Extractors: handler arguments the router fills before the handler runs.
//!
//!     fn create(ctx: *zg.Context, body: zg.Body(NoteInput)) !zg.Response
//!     fn list(ctx: *zg.Context, query: zg.Query(Page)) !zg.Response
//!
//! A body that does not parse or breaks a rule is a 422, a query a 400,
//! both with every field error; the handler never sees bad input.

pub const Kind = enum { body, query };

/// The request body, parsed as JSON into `T` and validated (`zg.schema.parse`).
pub fn Body(comptime T: type) type {
    return struct {
        value: T,
        pub const zg_extract: Kind = .body;
        pub const Value = T;
    };
}

/// The query string, parsed into `T` and validated (`zg.schema.parseQuery`).
pub fn Query(comptime T: type) type {
    return struct {
        value: T,
        pub const zg_extract: Kind = .query;
        pub const Value = T;
    };
}

/// Which extractor `T` is, or null for anything else (path params).
pub fn kindOf(comptime T: type) ?Kind {
    return if (@typeInfo(T) == .@"struct" and @hasDecl(T, "zg_extract")) T.zg_extract else null;
}
