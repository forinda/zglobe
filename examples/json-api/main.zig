//! A typed CRUD API over notes, kept in memory until the database module
//! exists. Shows app state, validated bodies and who owns which memory.
//!
//!     zig build json-api               # http://127.0.0.1:8080 (PORT to change)
//!
//!     curl localhost:8080/health
//!     curl -i -d '{"title":"Buy milk"}' localhost:8080/notes
//!     curl localhost:8080/notes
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

    /// Hard cap, so a client cannot fill the server's memory.
    const max_notes = 10_000;

    fn deinit(s: *Store) void {
        for (s.notes.values()) |n| s.free(n);
        s.notes.deinit(s.gpa);
    }

    fn free(s: *Store, n: Note) void {
        s.gpa.free(n.title);
        s.gpa.free(n.body);
    }

    /// A note built from `input` with strings copied into `gpa`.
    fn own(s: *Store, id: u64, in: NoteInput) !Note {
        const title = try s.gpa.dupe(u8, in.title.value);
        errdefer s.gpa.free(title);
        return .{ .id = id, .title = title, .body = try s.gpa.dupe(u8, in.body.value), .done = in.done };
    }
};

/// A note copied into the request arena: safe to use after the lock is released.
fn copy(arena: std.mem.Allocator, n: Note) !Note {
    return .{ .id = n.id, .title = try arena.dupe(u8, n.title), .body = try arena.dupe(u8, n.body), .done = n.done };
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

fn list(ctx: *zg.Context) !zg.Response {
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    const out = try ctx.arena.alloc(Note, store.notes.count());
    for (store.notes.values(), out) |n, *o| o.* = try copy(ctx.arena, n);
    return ctx.json(.{ .notes = out });
}

fn show(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    const n = store.notes.get(p.id) orelse return notFound(ctx);
    return ctx.json(try copy(ctx.arena, n));
}

fn create(ctx: *zg.Context) !zg.Response {
    const in = switch (try readInput(ctx)) {
        .ok => |v| v,
        .response => |r| return r,
    };
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    if (store.notes.count() >= Store.max_notes)
        return ctx.jsonStatus(.insufficient_storage, .{ .error_message = "the note limit is reached" });

    // Everything that can fail happens before the store takes the note: once
    // `put` succeeds the store owns it, and the errdefer must not free it.
    const note = try store.own(store.next_id, in);
    errdefer store.free(note);
    var res = try ctx.jsonStatus(.created, try copy(ctx.arena, note));
    res.location = try std.fmt.allocPrint(ctx.arena, "/notes/{d}", .{note.id});
    try store.notes.put(store.gpa, note.id, note); // the last step that can fail
    store.next_id += 1;
    return res;
}

fn replace(ctx: *zg.Context, p: struct { id: u64 }) !zg.Response {
    const in = switch (try readInput(ctx)) {
        .ok => |v| v,
        .response => |r| return r,
    };
    const store = try ctx.state(Store);
    try store.mutex.lock(ctx.io);
    defer store.mutex.unlock(ctx.io);
    const slot = store.notes.getPtr(p.id) orelse return notFound(ctx);

    const note = try store.own(p.id, in);
    store.free(slot.*);
    slot.* = note;
    return ctx.json(try copy(ctx.arena, note));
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
