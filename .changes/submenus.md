**Submenus:** a `MenuItem` with `items` opens them beside it, hovered or with Right/Enter; Left or Escape closes
it. `contextMenu` now returns a `MenuPick` (`.item`, and `.sub` for a choice in the submenu) instead of the item's
index: write `|p| ... p.item` where you wrote `|i| ... i`. `MenuChoice` gains `.sub` too.
