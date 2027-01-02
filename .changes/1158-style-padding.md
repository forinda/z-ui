**A style's `padding` is the widget's own padding**, not a spacing token: a panel styled with `padding = 0`
no longer zeroes every gap inside it. The theme's `spacing` inside a styled widget stays the theme's; to change
it, style the widgets inside or set the theme's `spacing`.
