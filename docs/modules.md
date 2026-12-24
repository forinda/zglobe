# Modules

How Z Globe splits into modules, what each one owns, and a sketch of the code a user would write with it. Every
code sample is a sketch to test how it reads: none of these names exist yet.

The aim is an API you can write in an afternoon. Each module names where its best idea comes from, across the web
community.

## The safety claim, stated honestly

Zig is not memory safe the way safe Rust is: the compiler does not track lifetimes or prevent data races. Z Globe's
claim is narrower and testable: **a server built with Z Globe has no memory bugs a user can write by accident**,
because the framework's shape removes the places they come from.

| Bug class | How Z Globe closes it |
| --- | --- |
| Leaks, use-after-free of request data | One arena per request. Everything a handler allocates dies with the request; user code never calls `free`. Data kept past the request is copied out explicitly (`ctx.keep(x)`). |
| Buffer overflows, bad indexes | Apps build in `ReleaseSafe` by default: bounds, overflow, null and `unreachable` checks stay on in production. |
| Crashes on hostile input | Every parser (HTTP, JSON, form, multipart, cookies, templates' escaping) returns an error, never panics, and has a fuzz test. Today that test runs over its seed inputs in `zig build test`; `zig build test --fuzz` waits on a panic in Zig 0.17's own fuzzer. |
| Unbounded memory per request | Hard limits on header count, header size, body size and JSON depth, set once in config, checked before allocation. |
| Leaks in framework code | Every test runs on `std.testing.allocator`, which fails on a leak, double free or use-after-free. |
| Data races | No shared mutable state in user code: the app's shared things (DB pool, cache, config) are behind types that do their own locking. |
| SQL injection, XSS | Queries are parameterised by construction (no string-built SQL in the API); templates escape by default, raw output is a named function. |

The proof is a benchmark app (see Examples) under fuzzing and a load test, run in CI with leak detection on.

## Code layout

Every module has the same shape, so a file stays small enough to read in one sitting:

```
src/http.zig            facade: re-exports the module's public names, nothing else
src/http/request.zig    one concern per file
src/http/response.zig
tests/http_test.zig     the module's tests, importing `zglobe` as an app would
```

A module that is one concern (today `server.zig`) stays a single file until it isn't. Tests never live in `src/`:
they use only the public API, which keeps that API honest.

## Layers

Lower layers never import higher ones. A user can stop at any layer: the core alone is a small HTTP framework.

```
4  Tooling        cli, testing
3  Platform       jobs, scheduler, mail, cache, events, storage, realtime
2  Web            views, forms, session, auth, inertia, static
1  Data           schema, json, db, query, model, migrate, seed
0  Core           http, router, context, middleware, config, log, time
```

Status column: **v1** is needed for the first useful release, **later** waits until v1 is in real use, **no** is out
of scope.

## Layer 0: core

| Module | Owns | Idea from | Status |
| --- | --- | --- | --- |
| `http` | HTTP/1.1 server on `std.Io`, request parser with limits, response writer, keep-alive | Go `net/http` | v1 |
| `router` | Comptime route table, typed path params, route groups, named routes, feature modules | KZig, Axum, NestJS modules | v1 |
| `context` | Per-request `Context`: arena, request, response helpers, typed extractors | Axum extractors, Hono `c` | v1 |
| `middleware` | `before`/`after` functions, onion order, per group; guards per route | Express, NestJS guards | v1 |
| `config` | Typed config struct loaded from env and `.env`, checked at startup | Spring Boot, 12-factor | v1 |
| `log` | Structured logs, request id, one line per request | Go `slog`, Spring Boot Actuator (`/health`) | v1 |
| `time` | Dates, zones, durations (`zui.time`) | Temporal | v1 |

```zig
// router + context: params are a struct, parsed and checked before the handler runs.
// A bad `id` is a 404, not a crash.
pub fn show(ctx: *zg.Context, params: struct { id: u64 }) !zg.Response {
    return ctx.text("post {d}", .{params.id});
}

pub const routes = zg.routes(.{
    .{ .get, "/posts/:id", show },
    zg.group("/admin", .{ .middleware = &.{auth.Required} }, .{
        .{ .get, "/", admin.dashboard },
    }),
});
```

```zig
// middleware: a type with `before`, `after` or both. `before` returns a
// response to stop, or `null` to go on; `after` can change the response.
pub const Required = struct {
    pub fn before(ctx: *zg.Context) !?zg.Response {
        if (ctx.session.user_id == null) return ctx.redirect("/login");
        return null;
    }
};
```

```zig
// config: one struct. A missing or malformed env var stops the server at startup.
pub const Config = struct {
    port: u16 = 8080,
    database_url: []const u8,
    max_body: zg.Bytes = .mib(2),
};
```

## Layer 1: data

| Module | Owns | Idea from | Status |
| --- | --- | --- | --- |
| `schema` | Field types with rules (`String(.{ .min, .max })`, `Email`, `Int(.{...})`), validation, error lists per field | Zod, Valibot | v1 |
| `json` | Parse into and write from schema structs, with depth and size limits | Serde, `std.json` | v1 |
| `db` | Connection pool, drivers (Postgres first, SQLite per decision D1), transactions | Go `database/sql` | v1 |
| `query` | Query builder checked against the struct at comptime: unknown column is a compile error | Drizzle, Ecto, Kysely | v1 |
| `model` | Struct to table and back, relations (`belongs_to`, `has_many`), timestamps | Ecto schemas, Drizzle | v1 |
| `migrate` | Migrations from the struct, with rename hints; up, down, status | Rails, Laravel, Drizzle Kit | v1 |
| `seed` | Factories and seeders from the same struct | Laravel factories, Rails fixtures | later |

```zig
// schema: the struct is the schema. Layers compose with plain struct fields.
pub const NewPost = struct {
    title: zg.String(.{ .min = 3, .max = 120 }),
    body: zg.String(.{ .max = 20_000 }),
    tags: zg.List([]const u8, .{ .max = 5 }) = .empty,
};

pub fn create(ctx: *zg.Context, input: zg.Body(NewPost)) !zg.Response {
    // Reaching here means the body parsed and passed every rule.
    // A failure answered 422 with per-field errors already.
    const post = try ctx.db.insert(Post, input.value);
    return ctx.redirect(zg.url(show, .{ .id = post.id }));
}
```

```zig
// query: field names are checked against `Post` at compile time.
// `.where(.titel, ...)` does not compile.
const recent = try ctx.db.query(Post)
    .where(.published, .eq, true)
    .orderBy(.created_at, .desc)
    .limit(10)
    .all();
```

```zig
// model relations: declared on the struct, loaded explicitly (no lazy loading, no N+1 by surprise).
pub const Comment = struct {
    pub const table = "comments";
    id: zg.Id,
    post_id: zg.BelongsTo(Post),
    body: []const u8,
};

const post = try ctx.db.query(Post).with(.comments).find(id);
```

```zig
// migrate: renames need a hint, because a diff can't tell a rename from a drop.
pub const Post = struct {
    pub const table = "posts";
    pub const renamed = .{ .headline = .title }; // was `headline`
    // ...
};
```

```sh
zg migrate make    # write the next migration from the structs
zg migrate up
zg migrate status
```

## Layer 2: web

| Module | Owns | Idea from | Status |
| --- | --- | --- | --- |
| `views` | Templates compiled at build time, typed against the data passed in, escaped by default, layouts and partials | Askama, templ | v1 |
| `forms` | Form and multipart parsing into schema structs, CSRF tokens, old input on error | Django, Rails | v1 |
| `session` | Signed cookie sessions, flash messages, store behind one type (cookie, DB) | Rails, Phoenix | v1 |
| `auth` | Password hashing (`std.crypto` argon2), login, guards, API tokens | Django auth, Phoenix `gen.auth` | v1 |
| `static` | Static files with ETag and cache headers, safe path joining | every framework | v1 |
| `inertia` | Typed bridge: a route's props struct becomes the page's TypeScript type | Inertia, tRPC | later |
| `openapi` | OpenAPI document generated from routes and schema structs, served at `/openapi.json` | FastAPI, Hono | v1 |
| `i18n` | Translations by key | Rails, Django | later |

```zig
// views: the template is checked against the struct at build time.
// `{{ post.titel }}` is a build error, not a blank on the page.
return ctx.render("posts/show", .{ .post = post, .comments = comments });
```

```html
<!-- views/posts/show.zg.html -->
@layout("layouts/app")
<h1>{{ post.title }}</h1>          <!-- escaped -->
<div>{{ zg.raw(post.body_html) }}</div>  <!-- raw is named, so it shows in review -->
@for(comments) |c| { <p>{{ c.body }}</p> }
```

```zig
// inertia: props are a struct; the build writes `ShowProps` to a .d.ts file for the UI.
pub fn showPage(ctx: *zg.Context, params: struct { id: u64 }) !zg.Response {
    const post = try ctx.db.find(Post, params.id) orelse return error.NotFound;
    return ctx.page("Posts/Show", ShowProps{ .post = post });
}
```

## Layer 3: platform

All later. They wait until an app built on v1 needs them.

| Module | Owns | Idea from |
| --- | --- | --- |
| `jobs` | Background jobs with a typed payload struct, retries, DB-backed queue first | Laravel queues, Sidekiq, Oban |
| `scheduler` | Cron-style tasks declared in code | cron, Oban cron |
| `mail` | SMTP, mail views from `views` | Action Mailer, Swoosh |
| `cache` | Get/put/remember with TTL; memory first, Redis later | Rails cache, Django cache |
| `events` | In-process events and listeners | Phoenix PubSub, Node EventEmitter |
| `storage` | Local disk first, S3-compatible later | Active Storage, Django storages |
| `realtime` | Server-sent events first, WebSockets later | Phoenix Channels, Socket.IO |

```zig
// jobs: the payload is a struct, so it is validated and serialised by `schema` and `json`.
pub const SendWelcome = struct {
    user_id: u64,
    pub fn run(ctx: *zg.JobContext, job: SendWelcome) !void {
        const user = try ctx.db.find(User, job.user_id) orelse return;
        try ctx.mail.send(.{ .to = user.email, .view = "mail/welcome", .data = .{ .user = user } });
    }
};

try ctx.jobs.push(SendWelcome{ .user_id = user.id });
```

## Layer 4: tooling

| Module | Owns | Idea from | Status |
| --- | --- | --- | --- |
| `cli` | `zg new`, `zg migrate`, `zg routes`, `zg serve` (rebuild on change) | Laravel Artisan, Rails CLI, Nest CLI | v1 (new, migrate, routes) |
| `testing` | In-process requests without a socket, a test DB per test, leak checks on | Go `httptest`, Django test client | v1 |

```zig
test "creating a post redirects to it" {
    var app = try zg.testing.app(App, .{});
    defer app.deinit(); // fails the test on any leak

    const res = try app.post("/posts", .{ .form = .{ .title = "Hello", .body = "World" } });
    try res.expectRedirect("/posts/1");
}
```

## Out of scope

Kept out so the kit stays small. Each can be its own package.

- A frontend build pipeline (Vite does it; `inertia` only writes types).
- A JS-style component system or SPA router.
- HTTP/2 and HTTP/3 in the server itself: run behind a proxy (Caddy, nginx) for those.
- Many databases at once: SQLite and Postgres, nothing more until both are solid.
- An admin panel generator.

## Examples

Each example is a real app in `examples/`, built and tested in CI. Each one proves one claim.

| Example | Modules it uses | What it proves |
| --- | --- | --- |
| `hello` | core | The smallest app is one file and reads like plain Zig |
| `json-api` | core, schema, json, db, query | A typed CRUD API with validation, no hand-written SQL |
| `blog` | core, data, views, forms, session, auth | The full stack: models, pages, forms and login in one app |
| `hardened` | core, schema, json | The safety claim: fuzzed parsers, hostile-input test suite, load test with leak detection |
| `inertia-app` | blog plus inertia | Typed props shared with a TypeScript UI |

## Build order

Each step ships with its example. Milestones, epics and stories: [roadmap.md](roadmap.md) and the GitHub issues.

1. `http`, `router`, `context`, `config`, `log`, `testing` (in-process) ⇒ `hello`, `hardened` (core part)
2. `schema`, `json` ⇒ `json-api` without a database
3. `db` (Postgres first, SQLite per decision D1), `query`, `model` ⇒ `json-api` complete
4. `openapi` ⇒ `json-api` documents itself
5. `migrate`, `cli` (`migrate`, `routes`)
6. `time`
7. `views`, `forms`, `session`, `auth`, `static` ⇒ `blog`
8. `inertia` ⇒ `inertia-app`
9. Platform modules, one at a time, when an app asks for them
