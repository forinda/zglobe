# Roadmap

What it takes to make Z Globe a complete framework for building APIs, organised as milestones, epics and stories.
Every story has an acceptance check: it is done when that check passes, not when the code is written.

## What "complete" means here

The bar is what a team expects on day one from the frameworks Z Globe borrows from (Express, Laravel, Spring Boot,
Rails, Go, NestJS, Django, FastAPI), narrowed to building APIs:

| Need | Seen in | Z Globe today |
| --- | --- | --- |
| HTTP server, routing, typed params, middleware | all | Server, router and typed params done; no middleware yet |
| Request validation with field errors | FastAPI, Laravel, NestJS | `schema` done for JSON bodies; query params parsed by hand |
| Config from env, checked at startup | Spring Boot, Rails | Not started |
| Structured logs, request ids, health, metrics | Spring Boot Actuator, Go | `zg.health` only |
| Database access, pool, transactions, query builder | Rails, Laravel, Django, Go `database/sql` | Not started |
| Migrations and seeding | Rails, Laravel, Django | Not started |
| API docs generated from code | FastAPI, NestJS | Not started |
| Auth: password hashing, sessions, tokens | Django, Laravel, Rails | Not started |
| Background jobs, scheduling, mail, cache | Laravel, Rails | Not started |
| CLI: new project, generators, migrate, routes | Laravel, Rails, Nest | Not started |
| In-process HTTP testing | Go `httptest`, Django, Laravel | Tests use a real socket; no helper yet |
| Graceful shutdown, timeouts, limits | Go, Spring Boot | Timeouts and limits done; no shutdown |

## What Zig 0.17 gives us, and the gaps

Checked against the standard library in Zig 0.17:

| Building block | In std | Consequence |
| --- | --- | --- |
| Password hashing (argon2, bcrypt, scrypt, pbkdf2) | Yes | Auth needs no dependency |
| HMAC, SHA-1/2/3, AES-GCM, ChaCha20, Ed25519, ECDSA | Yes | Signed cookies, CSRF, API tokens, WebSocket handshake |
| TLS client | Yes | Postgres over TLS, outgoing HTTPS, SMTP |
| TLS server | **No** | Serve behind a proxy (Caddy, nginx) for HTTPS; see decision D2 |
| gzip (flate) | Yes, both ways | Response compression |
| zstd, xz | Decode only | No zstd or xz response compression without a new encoder |
| HTTP client | Yes | Webhooks, outgoing calls |
| `Io` backends: threaded, io_uring, kqueue | Yes | The server runs on threaded today; evented later (D5) |
| inotify | Yes (Linux) | Dev server rebuild on change |
| SQLite | **No** | Needs the C library; see decision D1 |
| Postgres | No (wire protocol is ours to write) | SCRAM-SHA-256 is pbkdf2 + HMAC, both in std |
| Fuzzer | Present, but panics in 0.17 | Fuzz tests run over seeds only until Zig fixes it |

## Decisions to make

Each is an issue labelled `decision`: [D1](https://github.com/forinda/zglobe/issues/6), [D2](https://github.com/forinda/zglobe/issues/7), [D3](https://github.com/forinda/zglobe/issues/8),
[D4](https://github.com/forinda/zglobe/issues/9), [D5](https://github.com/forinda/zglobe/issues/10), [D6](https://github.com/forinda/zglobe/issues/11). Close it with the choice made. Each blocks the stories that name it.

- **D1. SQLite.** It is a C library, which breaks "only the standard library". Options: vendor the amalgamation behind a
  build option, or Postgres only until a pure-Zig option exists. Recommendation: Postgres first (pure Zig), SQLite as an
  opt-in vendored dependency for tests and small apps. Blocks E6.6.
- **D2. TLS termination.** std has no TLS server. Recommendation: document "run behind a proxy" for v1; revisit when std
  grows a server.
- **D3. Migration style.** Diff structs against the live database (Prisma, Drizzle) or generate files to commit (Rails).
  Recommendation: generate files from the struct diff and commit them; never apply a diff unseen. Blocks E7.
- **D4. Windows.** The non-blocking send is POSIX only. Decide whether v1 supports Windows. Blocks E1.8.
- **D5. Evented `Io`.** Threaded today; io_uring/kqueue would serve more connections per core. Decide after benchmarks
  (E5.5). Blocks E1.9.
- **D6. The name.** "Z Globe" is a working name. Decide before v1.0 (E13.6).

## Milestones

Each milestone ends with a gate: one runnable check that proves it.

| Milestone | Goal | Gate |
| --- | --- | --- |
| **zglobe v0.1.0** · Solid API core | Everything an API needs before a database: typed query and body, middleware, config, logs, shutdown, CI | `examples/json-api` has no hand-written parsing, CI is green, and Debug's leak check passes when it exits |
| **zglobe v0.2.0** · Data | Postgres, a checked query builder, models, migrations, time | `json-api` runs on Postgres; a migration adds, changes and renames a column |
| **zglobe v0.3.0** · Contracts and tooling | OpenAPI from code, the `zg` CLI, the dev server | `json-api` serves an `/openapi.json` that an external validator accepts; `zg new` makes a project that builds |
| **zglobe v0.4.0** · Auth and web | Users, sessions, tokens, CSRF, forms, templates, static files | `examples/blog`: sign up, log in, write a post |
| **zglobe v0.5.0** · Platform | Jobs, scheduler, cache, mail, events, storage, realtime | The blog sends a welcome mail from a background job |
| **zglobe v1.0.0** · Production | Hardening, performance, stable API, docs | `examples/hardened` passes fuzzing, a load test and leak checks in CI; the public API is frozen |

Done before milestones began (PRs #1 to #5): HTTP/1.1 parser with limits and smuggling guards, typed router with
404/405 and `Allow`, schemas with nested rules and bounded memory, the server with keep-alive, pipelining and read and
write deadlines, typed app state, `zg.health`, `examples/hello` and `examples/json-api`.

## Labels

GitHub's default labels stay (`bug`, `documentation`, `enhancement`, `good first issue`, `help wanted`, `question`,
`duplicate`, `invalid`, `wontfix`). Added:

| Label | Meaning |
| --- | --- |
| `epic` | A group of stories with one goal |
| `story` | One deliverable with an acceptance check |
| `security` | Closes or affects a security property |
| `decision` | A choice to make before work starts |
| `chore` | Build, CI, refactor; no user-facing change |
| `area:http` `area:router` `area:schema` `area:server` | Core modules |
| `area:config` `area:observability` `area:testing` `area:ci` | Running and checking apps |
| `area:db` `area:migrate` `area:openapi` `area:time` | Data and contracts |
| `area:auth` `area:web` `area:platform` `area:cli` `area:docs` | Higher layers |
| `priority:high` | Blocks the milestone gate |
| `priority:medium` | Belongs in the milestone |
| `priority:low` | Can slip to the next milestone |
| `size:S` `size:M` `size:L` | About a day, a few days, a week or more |

A story carries `story`, its epic's area labels, one priority and one size.

## Epics

The stories, with their acceptance checks, labels and milestones, are GitHub issues: each epic lists its stories as
sub-issues. Ideas and changes go there, not here.

| Epic | Area | Stories |
| --- | --- | --- |
| [E1](https://github.com/forinda/zglobe/issues/12) | Core HTTP and server | 9 |
| [E2](https://github.com/forinda/zglobe/issues/13) | Routing and handlers | 8 |
| [E3](https://github.com/forinda/zglobe/issues/14) | Validation and JSON | 5 |
| [E4](https://github.com/forinda/zglobe/issues/15) | Configuration and observability | 4 |
| [E5](https://github.com/forinda/zglobe/issues/16) | Testing and quality | 5 |
| [E6](https://github.com/forinda/zglobe/issues/17) | Data access | 7 |
| [E7](https://github.com/forinda/zglobe/issues/18) | Migrations and seeding | 4 |
| [E8](https://github.com/forinda/zglobe/issues/19) | API contracts | 3 |
| [E9](https://github.com/forinda/zglobe/issues/20) | Security and auth | 6 |
| [E10](https://github.com/forinda/zglobe/issues/21) | Web layer | 5 |
| [E11](https://github.com/forinda/zglobe/issues/22) | Platform services | 7 |
| [E12](https://github.com/forinda/zglobe/issues/23) | Tooling | 5 |
| [E13](https://github.com/forinda/zglobe/issues/24) | Docs, examples and release | 7 |

Browse by milestone: [milestones](https://github.com/forinda/zglobe/milestones). How to pick up a story:
[CONTRIBUTING.md](../CONTRIBUTING.md).
