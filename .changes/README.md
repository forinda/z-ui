# Change files

A pull request can add a file here, `.changes/<any-name>.md`, holding its line in the changelog, written for app
authors. Without one, the pull request's title is its line. The release pull request gathers these files into
`CHANGELOG.md` and deletes them (`docs/releasing.md`).

Write one when the title isn't enough: a feature worth a sentence, or a change apps must react to. **A breaking change
(a `!` in the title) must have one**, saying what changed and what to write instead; CI checks.

The file is a list item's text, markdown allowed; the section (Added, Changed, Fixed) and the **Breaking:** mark come
from the pull request's title, and its number is added:

```markdown
**Text APIs** moved under `zui.text`: `zui.run` is `zui.text.run`, and the same for `hit`, `wrap`, `utf8`,
`grapheme`, `bidi`, `linebreak`, `category` and `fuzzy`.
```

Several files in one pull request make several lines.
