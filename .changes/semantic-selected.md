**Semantic tree**: a tab shown and a list, tree or table row selected now say `selected` (was `checked`); a list with
`tree` is a `tree` of `treeitem`s. Read `state.selected` where you read `state.checked` for these, and describe your
own tabs and rows with `.selected = ...`. New: states `checkable`, `expandable`, `has_popup`, `busy`; roles `tree`,
`treeitem`, `link`, `toolbar`, `alert`, `tab_panel`; relations `labelled_by`, `described_by`, `controls` (and
`Frame.relate`), exported over AT-SPI; `beginPanel`/`endPanel` for a panel that holds its widgets; `TabsOptions.panel`.
