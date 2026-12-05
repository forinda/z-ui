# Releasing zui

How to cut a release, using v0.1.0 as the example.

1. **Open a release pull request** (`<issue>-release`) that does three things:
   - Bumps `.version` in `build.zig.zon`.
   - Moves the changelog's `[Unreleased]` entries under a new `## [x.y.z] - YYYY-MM-DD` heading, with links at the bottom.
   - Links a website pull request that updates the install line (`#vx.y.z`) and the Features page.
   CI's `package` job builds a fresh app against zui fetched as a package (`test/consumer/check.sh`), so a broken
   `build.zig.zon` (a path missing from `.paths`, say) fails there.
2. **Merge both pull requests.** If the merge happens on a later day, correct the changelog date in the same pull request first.
3. **Tag the merge commit on main and push the tag:**

   ```sh
   git checkout main && git pull --ff-only
   git tag -a v0.1.0 -m "zui v0.1.0"
   git push origin v0.1.0
   ```

4. **Create the GitHub release from the tag**, with that version's changelog section as its notes:

   ```sh
   # The section from its heading to the next one, or to the links at the end.
   sed -n '/^## \[0.1.0\]/,/^\(## \[\|\[Unreleased\]:\)/p' CHANGELOG.md | sed '$d' > notes.md
   gh release create v0.1.0 --title "zui v0.1.0" --notes-file notes.md && rm notes.md
   ```

5. **Check the install line in a fresh directory.** Follow the getting started guide with
   `zig fetch --save git+https://github.com/forinda/z-ui#v0.1.0`, then run `zig build`.
6. **Close the milestone.**

A tag is never moved once pushed: a fix ships as the next patch version.
