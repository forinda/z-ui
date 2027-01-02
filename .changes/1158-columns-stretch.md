**Builder columns stretch their children across** by default (`cross_align = .stretch`, as CSS flex columns):
`column`, `scroll`, `panel` and `contextMenu`. A column whose children should keep their own width sets
`.set(.cross_align, .start)`; `.width = .grow` on each child of a fixed-width column is no longer needed.
