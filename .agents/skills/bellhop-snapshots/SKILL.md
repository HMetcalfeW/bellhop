---
name: bellhop-snapshots
description: Render Bellhop's UI snapshots locally and inspect changed images before calling UI work done. Use for any change that alters what the island, its rows, peeks or settings pages show, when grading a UI PR, after merging main into a UI branch, or when updating docs/screens.
---

# Render and look at Bellhop's UI

Saying "the renders match" is not an inspection. Look at each image that changed and say what you
saw in it.

## Rules

- Run the app binary only as `Bellhop --snapshot <dir>`. Any other invocation, including `--help`
  or no arguments, launches a second live app. Never add `--local-icons` to anything you commit.
- Render from the release build output, not from a signed `.app` bundle. In a sandbox the bundle
  exits with status 134.
- Renders go to a scratch dir. `docs/screens` changes only inside the PR that changed the UI, and
  only for the shots that change.

## 1. Render

For a UI PR grade, render locally from the pinned PR head in the grading checkout.

```sh
swift build -c release $BELLHOP_SWIFTPM_FLAGS     # the flags matter only in a sandbox
bin="$(swift build -c release --show-bin-path)"
scratch="$(mktemp -d)"
shots="$scratch/shots"
mkdir "$scratch/bellhop-home" "$scratch/codex-home"
BELLHOP_HOME="$scratch/bellhop-home" CODEX_HOME="$scratch/codex-home" "$bin/Bellhop" --snapshot "$shots"
```

If you already ran `scripts/gate.sh`, reuse its `<out>/snapshots` for local inspection. The script
prints the NEW (no committed PNG) and STALE (committed, no longer rendered) names.

To find NEW and STALE names without a local gate, compare the rendered PNG names against
`docs/screens` in the checkout of the graded head.

```sh
find "$shots" -type f -name '*.png' -exec basename {} \; | LC_ALL=C sort > "$scratch/rendered.txt"
find docs/screens -type f -name '*.png' -exec basename {} \; | LC_ALL=C sort > "$scratch/committed.txt"
LC_ALL=C comm -23 "$scratch/rendered.txt" "$scratch/committed.txt"  # NEW
LC_ALL=C comm -13 "$scratch/rendered.txt" "$scratch/committed.txt"  # STALE
```

Random film grain can change PNG bytes. Identify affected shots from the UI diff.
`git diff origin/main --stat -- Sources/Bellhop` shows which files changed, and
`rg '<view name>' Sources/Bellhop/Snapshot.swift` shows which shots use the changed views.

## 2. Look

Open every NEW PNG and every image the change could affect with your image tool (Read in Claude
Code, the image viewer in Codex). Always open this stress set too, even when it looks unrelated:

- `0-idle-notch`, `1-collapsed`: no rim or seam where the island meets the camera housing
- `10-expanded-long-title`, `11-peek-long-title`: title not cut off by the runtime or the state text
- `3-expanded-long-folder-paths`, `3-expanded-distinct-folder-paths`: same-named folders stay distinct
- `settings-main-long`, plus the `settings-*` page you touched

For each image check:
- truncation and overlap
- alignment with neighbouring rows
- colour only where the design allows it (state dots, provider icons, settings tiles)
- light text contrast
- hover and focus states where the shot has them
- the Apple-native direction in the Design section of AGENTS.md

## 3. Report

Write one line per image: `<name>: <what you checked>, <what you saw>`. Report a defect with the
image path. If you could not view images, say so. Do not say the UI was checked.

## 4. Keep docs/screens in step

- A new shot in `Snapshot.swift` commits its PNG in the same PR: copy that one file from `$shots`
  into `docs/screens`, then stage it. Copy a changed shot the same way. Never copy the whole
  directory, because grain would rewrite every committed image.
- Delete intentionally retired shots from `docs/screens/` in the same UI PR.
- Merging main into a UI branch: render again after the merge. Shots added on both sides must both
  appear.
