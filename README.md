# Z Globe

A Laravel-style web framework for Zig: templating, a database layer and ORM, migrations and typed schemas in one
small, coherent kit.

> **Status: ideas.** Nothing is built yet. This repository is a Zig module with no features, and this README is the
> plan. The name is a working name.

## The idea

Laravel now exists in Rust (beta, 1 December 2026) and in Go (beta, 2 December 2026). Zig has no Laravel-class
framework yet. Z Globe is meant to fill that gap, the Zig way.

It grows out of [KZig](https://github.com/forinda/kzig), the Zig take on [KickJS](https://github.com/forinda/kick-js),
and borrows the best ideas from the JavaScript world: Zod-style typed schemas, and a typed Inertia-style bridge between
server routes and UI pages.

## Philosophy: simple first

- **Simple.** Few concepts, small modules, no magic you have to look up. If a feature needs a page of explanation,
  it is too big.
- **Readable by humans.** The Zig people write with Z Globe reads like plain Zig: structs and functions. Comptime
  tricks stay inside the framework, never in user code.
- **Comptime does the heavy lifting.** Templates compiled at build time, queries checked against the schema before
  they run.
- **One struct is the source of truth.** A model's struct gives its validation, its table, its migration and its
  JSON. Nothing is written twice.
- **Structs, layered, not interfaces.** Schemas are plain structs, composed in layers.
- **From scratch, carefully.** Only the Zig standard library, and untrusted input (requests, JSON, form data) parsed
  defensively: an error, never a crash.

## What user code could look like

A sketch to test how it reads, not a designed API: none of these names exist yet.

```zig
const zg = @import("zglobe");

// One struct: validation, table, migration and JSON all come from it.
pub const Post = struct {
    pub const table = "posts";

    id: zg.Id,
    title: zg.String(.{ .min = 3, .max = 120 }),
    body: []const u8,
    published: bool = false,
    created_at: zg.Timestamp,
};

// A route: a plain function with typed params and a typed page.
pub fn show(ctx: *zg.Context, params: struct { id: u64 }) !zg.Page {
    const post = try ctx.db.find(Post, params.id) orelse return error.NotFound;
    return ctx.render("posts/show", .{ .post = post });
}

pub const routes = zg.routes(.{
    .{ .get, "/posts/:id", show },
});
```

The test for every API: a junior developer reads it without help.

## Modules

| Module | What it does | Where the idea comes from |
| --- | --- | --- |
| Schema and validation | Typed schemas from structs, checked at comptime | Zod |
| Data modeling and ORM | Maps database tables to structs and back | Laravel |
| Migrations | Moves the database from one schema to the next | Laravel |
| Time | Dates, times, zones and durations (Temporal-style) | zui's `zui.time` |
| Templating | HTML templates compiled at build time | Laravel |
| Typed Inertia-style layer | A typed bridge between server routes and UI pages | Inertia |
| Routing | Routes, handlers and middleware | KZig, KickJS |

**Time.** [zui](https://github.com/forinda/z-ui) already has a calendar and time zone library written from
scratch (`zui.time`: plain dates and times, ISO 8601, TZif zones, durations, formatting). Z Globe needs the same for
timestamps, `created_at` and scheduling. The plan is to bring it in, or to publish it on its own for the Zig
community and have both depend on it.

## Roadmap

The schema layer comes first: mapping and migrations both come out of it.

1. **Readability check.** Write a tiny blog app (a model, routes, a query) by hand, as above, before any framework
   code. Gate: it reads cleanly.
2. **Schema and validation.** Comptime schemas from structs, composable in layers. Gate: one struct validates input
   and parses JSON.
3. **Model-to-table mapping.** The same struct maps to a table and back. Gate: read and write a row with no
   hand-written SQL.
4. **Migrations.** Changes generated from the schema, with an explicit rename hint on a field (a diff can't tell a
   rename from a drop). Gate: add, change and rename a column safely.
5. **Time.** `zui.time` brought in or published as its own package.
6. **Templating and routing.** Build-time templates, on top of the KZig routing work.
7. **Typed Inertia-style layer.** Once routes and models are stable.

## Prior art

| Project | What it is | What Z Globe does differently |
| --- | --- | --- |
| [Jetzig](https://github.com/jetzig-framework/jetzig) | Rails-style Zig framework: file-system routing, Zmpl templates, jobs, mail, cache, sessions | One struct for schema, table and migration; study its JetQuery models first |
| [Zap](https://github.com/zigzap/zap) | Microframework over the C library facil.io | All Zig, and the whole kit, not only the HTTP core |
| [Laravel for Rust](https://laravel.com/blog/introducing-laravel-for-rust) | Full Laravel on Axum and Tokio: struct models, compiled migrations, views, Inertia | Leads on comptime and simplicity rather than safety |
| Axum, Actix | Rust web toolkits | Batteries included: you don't assemble the rest yourself |

## Open questions

- Migrations: diff the schema against the live database (as Prisma and Drizzle do), or hand-written migration files
  (as Laravel does)?
- A new project, or KZig grown into a full framework?
- Which databases first?
- Its own HTTP core, or an existing Zig server?
- The final name.

## Build

Requires [Zig 0.17](https://ziglang.org/download/).

```sh
zig build test
```

## License

MIT: see [LICENSE](LICENSE).
