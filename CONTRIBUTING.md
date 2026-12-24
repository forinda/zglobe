# Contributing to Z Globe

Thanks for helping. This page is how work moves from an idea to a release.

## Where the work is

Everything planned is a GitHub issue, so the plan lives with the project rather than on anyone's machine:

- **Epics** (`epic`, titled `[E2] …`): a large area of work. Its stories are sub-issues, listed in its description.
- **Stories** (`story`): one deliverable with a **Done when** check. A story is one branch and one pull request.
- **Decisions** (`decision`, titled `[D1] …`): a choice to make first. Stories that wait on one say "Blocked by".
- **Milestones** (`zglobe v0.1.0` …): what ships together, each with a gate that proves it.

[`docs/roadmap.md`](docs/roadmap.md) holds the research behind the plan, the milestones and the decisions. The
issues are the source of truth for the stories themselves.

Labels: `area:*` says which module, `priority:high` blocks the milestone's gate, `priority:medium` belongs in it,
`priority:low` can slip; `size:S` is about a day, `size:M` a few days, `size:L` a week or more. `later` is opened
but not scheduled.

To propose something new, open an issue from a template: a **Story** if it fits an epic, a **Decision** if there is a
choice to make first, a **Bug** if something doesn't work as documented.

## Working on a story

1. Comment on the issue so nobody else picks it up.
2. Branch off `main`: `feat/typed-query`, `fix/chunked-limits`, `docs/getting-started`.
3. Make the change with its check. Code layout and style below.
4. Run these checks before you open the pull request (CI runs the same ones once story E5.1 lands):

   ```sh
   zig fmt --check src tests examples build.zig
   zig build test
   zig build test -Doptimize=ReleaseSafe
   ```

5. Open a pull request that closes the issue (`Closes #N`). Its title is a
   [conventional commit](https://www.conventionalcommits.org/): `feat(router): typed query params`,
   `fix(server): …`, `docs: …`. The title becomes the changelog line, so write it for people using Z Globe.
6. A breaking change has a `!` (`feat(router)!: …`) and adds a file to `.changes/` saying what changed and what to do
   instead.

Pull requests are merged with a merge commit, not squashed or rebased.

## Code layout

- Each module is a facade file, `src/<module>.zig`, that only re-exports public names, and a folder, `src/<module>/`,
  with one concern per file. A module that is one concern stays a single file until it isn't.
- Tests live in `tests/`, one file per module, and use only the public API (`@import("zglobe")`), as an app would.
  Never put `test` blocks in `src/`.
- Examples live in `examples/<name>/main.zig` and are built by `zig build test`.

## What a change must keep true

Z Globe's claim is that an app built with it has no memory bug a user can write by accident. Every change keeps that:

- **Untrusted input is an error, never a crash.** Parsers return errors; hostile cases get a test.
- **Every input has a limit**, checked before memory is used for it.
- **Every wait has a deadline.** No read, write or lock on behalf of a client waits forever.
- **Memory has one owner.** Request data lives in the request arena; anything kept longer is copied out under a lock.
- **Tests run on `std.testing.allocator`**, which fails on leaks, double frees and use after free.
- **ReleaseSafe stays the default** for apps: safety checks stay on in production.

Simplicity is the other half: plain structs and functions in user code, comptime inside the framework, nothing
written twice. If a feature needs a page of explanation, it is too big; split it.

## Security issues

Do not open a public issue for a vulnerability. Use GitHub's private vulnerability reporting: the repository's
Security tab, "Report a vulnerability".

## Releases

Releases are made from what was merged: each pull request's title, or its `.changes/` file, is its line in the
changelog. Nobody writes release notes by hand. The automation is story E13.3; until it lands, releases are tagged by
hand from `main`.
