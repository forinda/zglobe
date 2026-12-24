//! A typed CRUD API over notes, kept in memory until the database module
//! exists. Shows app state, validated bodies and who owns which memory.
//!
//!     zig build json-api               # http://127.0.0.1:8080 (PORT to change)
//!
//!     curl localhost:8080/health
//!     curl -i -d '{"title":"Buy milk"}' localhost:8080/notes
//!     curl localhost:8080/notes
//!     curl 'localhost:8080/notes?limit=10&after=20'     # pages of at most 100
//!     curl localhost:8080/notes/1
//!     curl -X PUT -d '{"title":"Buy oat milk","done":true}' localhost:8080/notes/1
//!     curl -i -X DELETE localhost:8080/notes/1

const std = @import("std");
const zg = @import("zglobe");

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

fn full(ctx: *zg.Context) !zg.Response {
    return ctx.jsonStatus(.insufficient_storage, .{ .error_message = "the store is full" });
}

fn notFound(ctx: *zg.Context) !zg.Response {
    return ctx.jsonStatus(.not_found, .{ .error_message = "no such note" });
}

/// Parse and check the body; on failure answer 422 with every field error.
fn readInput(ctx: *zg.Context) !union(enum) { ok: NoteInput, response: zg.Response } {
    return switch (try zg.schema.parse(NoteInput, ctx.arena, ctx.request.body)) {
        .ok => |v| .{ .ok = v },
        .invalid => |errors| .{ .response = try ctx.jsonStatus(.unprocessable_entity, .{ .errors = errors }) },
    };
}

const max_page = 100;

/// `?limit=N&after=ID`: up to `limit` notes (at most `max_page`) with an id
/// above `after`, and `next` to pass as `after` for the following page.
// ponytail: scans from the start for each page; index by id if stores grow past the 10k cap.
fn list(ctx: *zg.Context) !zg.Response {
    var limit: usize = 20;
    var after: u64 = 0;
    var params = std.mem.tokenizeScalar(u8, ctx.request.query, '&');
    while (params.next()) |param| {
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        const key, const value = .{ param[0..eq], param[eq + 1 ..] };
        if (std.mem.eql(u8, key, "limit")) {
            limit = std.fmt.parseInt(usize, value, 10) catch return badQuery(ctx);
            if (limit == 0 or limit > max_page) return badQuery(ctx);
        } else if (std.mem.eql(u8, key, "after")) {
            after = std.fmt.parseInt(u64, value, 10) catch return badQuery(ctx);
        }
    }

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

fn badQuery(ctx: *zg.Context) !zg.Response {
    return ctx.jsonStatus(.bad_request, .{ .error_message = "limit must be 1 to 100 and after a note id" });
}

fn show(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const note = blk: {
        const store = try ctx.state(Store);
        try store.mutex.lock(ctx.io);
        defer store.mutex.unlock(ctx.io);
        const n = store.notes.get(p.id) orelse break :blk null;
        break :blk try copy(ctx.arena, n);
    } orelse return notFound(ctx);
    return ctx.json(note);
}

fn create(ctx: *zg.Context) !zg.Response {
    const in = switch (try readInput(ctx)) {
        .ok => |v| v,
        .response => |r| return r,
    };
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
    } orelse return full(ctx);

    var res = try ctx.jsonStatus(.created, note);
    res.location = try std.fmt.allocPrint(ctx.arena, "/notes/{d}", .{note.id});
    return res;
}

fn replace(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const in = switch (try readInput(ctx)) {
        .ok => |v| v,
        .response => |r| return r,
    };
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
        .missing => notFound(ctx),
        .full => full(ctx),
    };
}

fn remove(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    const gone = store.notes.fetchOrderedRemove(p.id) orelse return notFound(ctx);
    store.free(gone.value);
    return .{ .status = .no_content };
}

const App = zg.Router(.{
    .{ .GET, "/health", zg.health },
    .{ .GET, "/notes", list },
    .{ .POST, "/notes", create },
    .{ .GET, "/notes/:id", show },
    .{ .PUT, "/notes/:id", replace },
    .{ .DELETE, "/notes/:id", remove },
});

pub fn main(init: std.process.Init) !void {
    const port_text = init.environ_map.get("PORT") orelse "8080";
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        std.log.err("PORT must be a number from 0 to 65535, got '{s}'", .{port_text});
        return error.BadPort;
    };

    var store: Store = .{ .gpa = init.gpa };
    defer store.deinit();

    var server: zg.Server(App) = try .init(init.gpa, init.io, .{
        .address = try .parse("127.0.0.1", port),
        .state = .of(&store),
    });
    defer server.deinit();

    std.log.info("listening on http://127.0.0.1:{d}", .{server.port()});
    try server.run();
}
