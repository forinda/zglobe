# Change files

A pull request can add a file here, `.changes/<any-name>.md`, holding its line in the changelog, written for people
using Z Globe. Without one, the pull request's title is its line.

Write one when the title isn't enough: a feature worth a sentence, or a change users must react to. **A breaking
change (a `!` in the title) must have one**, saying what changed and what to do instead. For Z Globe, breaking means
a public name, a signature, a default limit or a response format that an app relies on changed.

The file is a list item's text, markdown allowed. The section (Added, Changed, Fixed) and the **Breaking:** mark come
from the pull request's title:

```markdown
`ctx.json` takes the status as its first argument: `ctx.json(.created, note)`. Replace `ctx.jsonStatus(s, v)` with
`ctx.json(s, v)` and `ctx.json(v)` with `ctx.json(.ok, v)`.
```

The release pull request gathers these files into `CHANGELOG.md` and deletes them (roadmap story E13.3).
