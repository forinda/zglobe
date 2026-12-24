//! A typed CRUD API over notes, kept in memory until the database module
//! exists. Shows app state, typed bodies and queries,
//! a group with CORS, errors as problem answers, who owns which memory,
//! and how an app tests itself (at the end).
//!
//!     zig build json-api               # http://127.0.0.1:8080 (PORT to change)
//!                                      # Ctrl-C stops it gracefully; Debug reports any leak
//!
//!     curl localhost:8080/health
//!     curl -i -d '{"title":"Buy milk"}' localhost:8080/notes
//!     curl localhost:8080/notes
//!     curl 'localhost:8080/notes?limit=10&after=20'     # pages of at most 100
//!     curl localhost:8080/notes/1
//!     curl -X PUT -d '{"title":"Buy oat milk","done":true}' localhost:8080/notes/1
//!     curl -i -X DELETE localhost:8080/notes/1
//!     curl -i -X OPTIONS -H 'Origin: http://localhost:5173' \
//!          -H 'Access-Control-Request-Method: POST' localhost:8080/notes   # CORS preflight

const std = @import("std");
const zg = @import("zglobe");

// A handler that returns `error.NotFound` answers 404 as a problem:
// `{"type":"about:blank","title":"Not Found","status":404}`.

/// What a client sends. Every rule is checked before a handler sees it.
const NoteInput = struct {
    title: zg.String(.{ .min = 1, .max = 120 }),
    body: zg.String(.{ .max = 10_000 }) = .{ .value = "" },
    done: bool = false,
};

const Note = struct {
    id: u64,
    title: []const u8,
    body: []const u8,
    done: bool,
};

/// Shared by every request, so every access holds the lock. Notes live in
/// `gpa`, not in a request arena: a request copies what it needs out under
/// the lock, so a delete in another request can never free what it is using.
const Store = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    notes: std.AutoArrayHashMapUnmanaged(u64, Note) = .empty,
    next_id: u64 = 1,
    /// Bytes of title and body held, checked against `max_bytes`.
    bytes: usize = 0,

    /// Hard caps, so a client cannot fill the server's memory.
    const max_notes = 10_000;
    const max_bytes = 16 * 1024 * 1024;

    /// Whether a note of `size` bytes fits, after freeing `replacing` bytes.
    fn fits(s: *const Store, size: usize, replacing: usize) bool {
        return s.bytes - replacing + size <= max_bytes;
    }

    fn deinit(s: *Store) void {
        for (s.notes.values()) |n| s.free(n);
        s.notes.deinit(s.gpa);
    }

    fn free(s: *Store, n: Note) void {
        s.bytes -= n.title.len + n.body.len;
        s.gpa.free(n.title);
        s.gpa.free(n.body);
    }

    /// A note built from `input` with strings copied into `gpa`.
    fn own(s: *Store, id: u64, in: NoteInput) !Note {
        const title = try s.gpa.dupe(u8, in.title.value);
        errdefer s.gpa.free(title);
        const body = try s.gpa.dupe(u8, in.body.value);
        s.bytes += title.len + body.len;
        return .{ .id = id, .title = title, .body = body, .done = in.done };
    }
};

/// A note copied into the request arena: safe to use after the lock is released.
fn copy(arena: std.mem.Allocator, n: Note) !Note {
    return .{ .id = n.id, .title = try arena.dupe(u8, n.title), .body = try arena.dupe(u8, n.body), .done = n.done };
}

fn sizeOf(in: NoteInput) usize {
    return in.title.value.len + in.body.value.len;
}

/// `?limit=N&after=ID`, checked before `list` runs: a bad value is a 400
/// with field errors.
const Page = struct {
    limit: zg.Int(usize, .{ .min = 1, .max = 100 }) = .{ .value = 20 },
    after: u64 = 0,
};

/// Up to `limit` notes with an id above `after`, and `next` to pass as
/// `after` for the following page.
// ponytail: scans from the start for each page; index by id if stores grow past the 10k cap.
fn list(ctx: *zg.Context, query: zg.Query(Page)) !zg.Response {
    const limit = query.value.limit.value;
    const after = query.value.after;

    var page: std.ArrayList(Note) = .empty;
    var next: ?u64 = null;
    {
        const store = try ctx.state(Store);
        try store.mutex.lock(ctx.io);
        defer store.mutex.unlock(ctx.io);
        for (store.notes.values()) |n| {
            if (n.id <= after) continue;
            if (page.items.len == limit) {
                next = page.items[page.items.len - 1].id;
                break;
            }
            try page.append(ctx.arena, try copy(ctx.arena, n));
        }
    }
    return ctx.json(.{ .notes = page.items, .next = next });
}

fn show(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const note = blk: {
        const store = try ctx.state(Store);
        try store.mutex.lock(ctx.io);
        defer store.mutex.unlock(ctx.io);
        const n = store.notes.get(p.id) orelse break :blk null;
        break :blk try copy(ctx.arena, n);
    } orelse return error.NotFound;
    return ctx.json(note);
}

/// The body arrives parsed and checked: a bad one is a 422 before this runs.
fn create(ctx: *zg.Context, body: zg.Body(NoteInput)) !zg.Response {
    const in = body.value;
    const note = blk: {
        const store = try ctx.state(Store);
        try store.mutex.lock(ctx.io);
        defer store.mutex.unlock(ctx.io);
        if (store.notes.count() >= Store.max_notes or !store.fits(sizeOf(in), 0)) break :blk null;

        // Everything that can fail happens before the store takes the note:
        // once `put` succeeds the store owns it, and the errdefer must not free it.
        const owned = try store.own(store.next_id, in);
        errdefer store.free(owned);
        const out = try copy(ctx.arena, owned);
        try store.notes.put(store.gpa, owned.id, owned); // the last step that can fail
        store.next_id += 1;
        break :blk out;
    } orelse return error.InsufficientStorage;

    var res = try ctx.jsonStatus(.created, note);
    res.location = try std.fmt.allocPrint(ctx.arena, "/notes/{d}", .{note.id});
    return res;
}

fn replace(ctx: *zg.Context, p: struct { id: u64 }, body: zg.Body(NoteInput)) !zg.Response {
    const in = body.value;
    const Outcome = union(enum) { ok: Note, missing, full };
    const outcome: Outcome = blk: {
        const store = try ctx.state(Store);
        try store.mutex.lock(ctx.io);
        defer store.mutex.unlock(ctx.io);
        const slot = store.notes.getPtr(p.id) orelse break :blk .missing;
        if (!store.fits(sizeOf(in), slot.title.len + slot.body.len)) break :blk .full;

        const owned = try store.own(p.id, in);
        store.free(slot.*);
        slot.* = owned;
        break :blk .{ .ok = try copy(ctx.arena, owned) };
    };
    return switch (outcome) {
        .ok => |note| ctx.json(note),
        .missing => error.NotFound,
        .full => error.InsufficientStorage,
    };
}

fn remove(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    const gone = store.notes.fetchOrderedRemove(p.id) orelse return error.NotFound;
    store.free(gone.value);
    return .{ .status = .no_content };
}

/// A browser app on this origin may call the API; any other origin is refused.
const Cors = zg.cors(.{ .origins = &.{"http://localhost:5173"} });

/// `/health` on its own; the notes API in a group with CORS.
const App = zg.Router(.{
    .{ .GET, "/health", zg.health },
    zg.group("/notes", .{ .middleware = &.{Cors} }, .{
        .{ .GET, "/", list },
        .{ .POST, "/", create },
        .{ .GET, "/:id", show },
        .{ .PUT, "/:id", replace },
        .{ .DELETE, "/:id", remove },
    }),
});

/// Read at startup by `zg.config.load`: `PORT=3000` or a `.env` line.
const Config = struct {
    port: u16 = 8080,
};

pub fn main(init: std.process.Init) !void {
    // From the environment or `.env`; a bad PORT stops here with a clear error.
    const config = try zg.config.load(Config, init.arena.allocator(), init.io, init.environ_map, .{});

    var store: Store = .{ .gpa = init.gpa };
    defer store.deinit();

    var server: zg.Server(App) = try .init(init.gpa, init.io, .{
        .address = try .parse("127.0.0.1", config.port),
        .state = .of(&store),
    });
    defer server.deinit();

    std.log.info("listening on http://127.0.0.1:{d}", .{server.port()});
    try server.run();
}

// Tests, in-process with `zg.testing`: `zig build test` runs them.

const testing = std.testing;

fn testClient(store: *Store) zg.testing.Client(App) {
    return .init(testing.allocator, testing.io, .{ .state = .of(store) });
}

test "create, show, replace and delete a note" {
    var store: Store = .{ .gpa = testing.allocator };
    defer store.deinit();
    var client = testClient(&store);
    defer client.deinit();

    const created = try client.post("/notes", "{\"title\":\"Buy milk\"}");
    try testing.expectEqual(.created, created.status);
    try testing.expectEqualStrings("/notes/1", created.location.?);
    try testing.expectEqualStrings("{\"id\":1,\"title\":\"Buy milk\",\"body\":\"\",\"done\":false}", created.body);

    try testing.expectEqualStrings(created.body, (try client.get("/notes/1")).body);
    const replaced = try client.put("/notes/1", "{\"title\":\"Buy oat milk\",\"done\":true}");
    try testing.expectEqualStrings("{\"id\":1,\"title\":\"Buy oat milk\",\"body\":\"\",\"done\":true}", replaced.body);

    try testing.expectEqual(.no_content, (try client.delete("/notes/1")).status);
    try testing.expectEqual(.not_found, (try client.get("/notes/1")).status);
    try testing.expectEqual(.not_found, (try client.delete("/notes/1")).status);
    try testing.expectEqual(.not_found, (try client.put("/notes/1", "{\"title\":\"x\"}")).status);
}

test "a bad body is 422 with field errors" {
    var store: Store = .{ .gpa = testing.allocator };
    defer store.deinit();
    var client = testClient(&store);
    defer client.deinit();

    const res = try client.post("/notes", "{\"title\":\"\"}");
    try testing.expectEqual(.unprocessable_entity, res.status);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Unprocessable Entity\",\"status\":422,\"errors\":[{\"field\":\"title\",\"message\":\"is too short\"}]}", res.body);
    try testing.expectEqual(.unprocessable_entity, (try client.post("/notes", "not json")).status);
    try testing.expectEqual(0, store.notes.count());
}

test "the list pages with limit and after; bad values are 400" {
    var store: Store = .{ .gpa = testing.allocator };
    defer store.deinit();
    var client = testClient(&store);
    defer client.deinit();

    for (0..3) |_| _ = try client.post("/notes", "{\"title\":\"n\"}");
    const first = try client.get("/notes?limit=2");
    try testing.expectEqualStrings(
        "{\"notes\":[{\"id\":1,\"title\":\"n\",\"body\":\"\",\"done\":false},{\"id\":2,\"title\":\"n\",\"body\":\"\",\"done\":false}],\"next\":2}",
        first.body,
    );
    const rest = try client.get("/notes?limit=2&after=2");
    try testing.expectEqualStrings("{\"notes\":[{\"id\":3,\"title\":\"n\",\"body\":\"\",\"done\":false}],\"next\":null}", rest.body);

    for ([_][]const u8{ "/notes?limit=0", "/notes?limit=101", "/notes?limit=x", "/notes?after=-1", "/notes?limit=1&limit=2" }) |target|
        try testing.expectEqual(.bad_request, (try client.get(target)).status);
    const bad = try client.get("/notes?limit=0&after=x");
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"errors\":[{\"field\":\"after\",\"message\":\"has a value of the wrong type\"}]}", bad.body);
}

test "the notes API answers a CORS preflight for its own front end only" {
    var store: Store = .{ .gpa = testing.allocator };
    defer store.deinit();
    var client = testClient(&store);
    defer client.deinit();

    for ([_]struct { []const u8, bool }{ .{ "http://localhost:5173", true }, .{ "https://evil.com", false } }) |case| {
        const res = try client.request(.OPTIONS, "/notes", .{ .headers = &.{
            .{ .name = "Origin", .value = case[0] },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        } });
        try testing.expectEqual(.no_content, res.status);
        var allowed = false;
        for (res.headers) |h| allowed = allowed or std.mem.eql(u8, h.name, "Access-Control-Allow-Origin");
        try testing.expectEqual(case[1], allowed);
    }
}
