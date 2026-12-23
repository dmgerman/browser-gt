#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Daniel M. German <dmg@turingmachine.org>
# Assisted-by: Claude:claude-opus-5-5
#
# Check that every extension target announces the version Emacs expects.
#
# Emacs accepts a CLIENT_HELLO only when its version is exactly
# `browser-gt-version' (browser-gt.el).  Each target sends
# `version_name' from its manifest when it has one, else `version'
# (targets/*/src/background.js).  Both can be set in the shared
# `extension' block of config.json or in the target's overlay in
# `extensionTargets', and the overlay wins.  Chrome carries a lettered
# release ("0.96m") in `version_name'; Firefox has no `version_name',
# so its overlay sets `version'.  Forgetting one of them builds an
# extension that Emacs rejects, and the extension then stops trying to
# reconnect: 0.96m shipped a Firefox build announcing 0.96.
#
# Usage: scripts/check-version.py [TARGET ...]   (default: every target)

import json
import pathlib
import re
import sys


def announced_version(config, target):
    """The version TARGET's built manifest sends in CLIENT_HELLO."""
    base = config.get("extension", {})
    overlay = config.get("extensionTargets", {}).get(target, {})
    for key in ("version_name", "version"):
        for block in (overlay, base):
            if key in block:
                return block[key]
    return None


def main():
    extension_dir = pathlib.Path(__file__).resolve().parent.parent
    el_path = extension_dir.parent / "browser-gt.el"
    config = json.loads((extension_dir / "config.json").read_text())

    m = re.search(r'\(defconst browser-gt-version "([^"]*)"',
                  el_path.read_text())
    if not m:
        sys.exit(f"browser-gt-version not found in {el_path}")
    expected = m.group(1)

    targets = sys.argv[1:] or sorted(config.get("extensionTargets", {}))
    bad = [(t, announced_version(config, t)) for t in targets
           if announced_version(config, t) != expected]
    for target, got in bad:
        print(f"version mismatch: target {target} announces {got!r}, "
              f"browser-gt.el expects {expected!r} "
              f"(fix extensionTargets.{target} in config.json)")
    if bad:
        sys.exit(1)
    print(f"version {expected}: {', '.join(targets)}")


if __name__ == "__main__":
    main()
