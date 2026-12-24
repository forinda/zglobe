# Z Globe

A web framework for Zig that makes APIs easy to build: typed routes, typed schemas, a database layer and
migrations in one small, coherent kit, memory safe by construction.

> **Status: early.** Built so far: the HTTP/1.1 parser and server with graceful shutdown, the typed router with
> body and query extractors, groups, middleware, CORS, problem-details errors and request ids, schemas and an
> in-process test client, with runnable examples in `examples/hello` and `examples/json-api`. Everything else in this README is the plan:
> [roadmap](docs/roadmap.md), tracked as [issues](https://github.com/forinda/zglobe/issues) and
> [milestones](https://github.com/forinda/zglobe/milestones). The name is a working name.

## The idea

Most people who want a memory-safe web server reach for Rust. Z Globe sets out to show that Zig gets there too,
with comptime instead of a borrow checker, and that an API in Zig can be as quick to write as one in any language.

It grows out of [KZig](https://github.com/forinda/kzig), the Zig take on [KickJS](https://github.com/forinda/kick-js),
and borrows the best ideas from the JavaScript world: Zod-style typed schemas, and a typed Inertia-style bridge between
server routes and UI pages.

## Borrowing from the best

Z Globe takes the idea each framework got right and leaves the rest:

| From | What Z Globe takes |
| --- | --- |
| Express | Middleware as plain functions, in order; a tiny core you can read in an afternoon |
| Laravel | The whole kit in one place: migrations, queues, mail and a CLI that ship together |
| Spring Boot | Typed config checked at startup; health and metrics endpoints out of the box |
| Rails | Conventions over configuration; migrations and generators |
| Go | A standard-library-first HTTP core, `database/sql`-style pools, plain explicit errors |
| NestJS | Modules that group routes, guards and services by feature |
| Django | Batteries included, secure defaults (CSRF, escaping, password hashing) on from day one |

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
- **Memory safe by construction.** One arena per request, `ReleaseSafe` builds, limits on every input and fuzzed
  parsers: no memory bug a user can write by accident. How: [docs/modules.md](docs/modules.md#the-safety-claim-stated-honestly).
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

The full split, layers, status and a code sketch per module: [docs/modules.md](docs/modules.md). Every limit and its default: [docs/limits.md](docs/limits.md).

| Module | What it does | Where the idea comes from |
| --- | --- | --- |
| Schema and validation | Typed schemas from structs, checked at comptime | Zod |
| Data modeling and ORM | Maps database tables to structs and back | Ecto, Drizzle |
| Migrations | Moves the database from one schema to the next | Prisma, Drizzle Kit |
| Time | Dates, times, zones and durations (Temporal-style) | zui's `zui.time` |
| Templating | HTML templates compiled at build time | templ, Askama |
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
| Axum, Actix | Rust web toolkits | Same safety goal, reached with comptime and per-request arenas; batteries included |

## Open questions

- Migrations: diff the schema against the live database (as Prisma and Drizzle do), or hand-written migration files
  (as Rails does)?
- A new project, or KZig grown into a full framework?
- Which databases first?
- Its own HTTP core, or an existing Zig server?
- The final name.

## Build

Requires [Zig 0.17](https://ziglang.org/download/).

```sh
zig build test      # the tests; also builds the examples
zig build hello     # run examples/hello on http://127.0.0.1:8080 (PORT=3000 to change)
zig build json-api  # run examples/json-api: a CRUD API over notes, with /health
```

## Contributing

Pick a story from the [issues](https://github.com/forinda/zglobe/issues); [CONTRIBUTING.md](CONTRIBUTING.md) says how
work moves from a branch to a release.

## License

MIT: see [LICENSE](LICENSE).
