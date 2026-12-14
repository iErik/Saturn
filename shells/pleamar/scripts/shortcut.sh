#!/bin/sh
# saturn-shortcut N: runs one of Saturn's keyboard shortcuts (saturn.luau,
# `shortcut`) in the running Shell. Saturn's key bindings, which Saturn
# Settings writes into the Compositor's config, run it.
exec pleamar --say saturn "emit shortcut $1"
