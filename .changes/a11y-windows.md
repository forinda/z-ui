**Screen readers see every window**: each of an app's windows is its own frame under the application, its nodes at
paths of their own, its events and activation its own. `Bridge.takeRequests` now returns `[]const Bridge.Asked`
(`window`, `request`) in place of `[]const Bridge.Request`: an app driving the bridge itself reads `.request`, and does
it in the window `.window` names (0 is the main one). Apps using `Ui.run` change nothing.
