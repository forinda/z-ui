**High contrast**: frames draw with `Theme.highContrast()` of the app's theme when `ui.high_contrast` says so, or,
while it is null, when the desktop asks for more contrast (`ui.system.contrast`): an app's `true` or `false` wins over
the desktop's setting. Pure black or white behind, text at 7:1 (WCAG 1.4.6) on the pairs the audit checks, edges and
marks at 4.5:1, the accent and syntax hues kept; syntax colors are raised against the background only, not against a
selection behind them. A theme's `level` (`.aa`, `.aaa`) sets what `audit` asks; `Theme.Criterion` gained
`.text_enhanced` (1.4.6), so an exhaustive switch on it needs that arm. Audit lines now read `… is 4.48:1, under 4.5:1
(WCAG 1.4.3; #777777 on #ffffff)`.
