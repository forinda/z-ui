**The date field reads dates in words** ("tomorrow", "next fri", "12 dec", "13/02/2027") through `zui.time.natural`,
and tells what it read as it is typed, in words, in its description and, given its `beginField` as
`DateOptions.field` (with `widgets.date_field_hint` as the field's hint), on the field's message line, with a link to
a numeric date's other reading ("Did you mean 2 Jan 2027?"). `DateOptions.prefer` and `numeric` say how what wasn't
written is read. `widgets.parseDate` is gone: use `zui.time.iso.parseDate` for ISO 8601 text, or
`zui.time.natural.parse` for what people type. The field's description is the date in words, not `YYYY-MM-DD`, and
refusals say "On or after 3 December 2026".
