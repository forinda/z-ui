**Window controls follow the desktop's button layout**: with GNOME's `close,minimize,maximize:` (controls on the
left), `windowControls` draws only those the layout puts at the end (none there), and the rest are
`windowControlsStart`'s. An app with its own title bar (`Ui.title_bar = .app`) calls both, at the start and at the
end of its bar, and keeps room for the wider of the two on each side so a centered title stays centered.
