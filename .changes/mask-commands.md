**Masks in draw lists and SVG items**: `DrawList.Command` and `zui.media.svg.Item` have a new `end_mask` tag (a
group with a `mask` draws its mask up to it, then its content). A renderer or a walk over SVG items that switches on
every tag adds a case for it: skip it when you don't draw masks, or start drawing the group's content there.
