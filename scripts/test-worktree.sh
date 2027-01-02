#!/usr/bin/env bash
# Tests scripts/worktree.sh against a throwaway git repo and origin in a temp dir. Never touches
# this repository's worktrees.
set -euo pipefail
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/worktree.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-worktree-tests.XXXXXXXX")"
bg_pids=()
# shellcheck disable=SC2329  # runs from the EXIT trap
cleanup() {
  for p in ${bg_pids[@]+"${bg_pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
dir="$(cd "$dir" && pwd -P)"  # lsof reports resolved paths

# A bare origin, a main checkout named proj, and one commit on main.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git init -q --bare -b main "$dir/origin.git"
git init -q -b main "$dir/proj"
git -C "$dir/proj" remote add origin "$dir/origin.git"
echo base > "$dir/proj/a.txt"
git -C "$dir/proj" add a.txt
git -C "$dir/proj" commit -q -m base
git -C "$dir/proj" push -q origin main
export BELLHOP_WORKTREES="$dir/wts"
unset CODEX_SANDBOX
wts="$dir/wts"

fail=0
out=""
code=0

# wt ARGS... : runs worktree.sh from the main checkout of the throwaway repo.
wt() {
  code=0
  out="$(cd "$dir/proj" && "$SCRIPT" "$@" 2>&1)" || code=$?
}
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
# shellcheck disable=SC2329
exists() { [ -e "$1" ]; }
# shellcheck disable=SC2329
absent() { [ ! -e "$1" ]; }
# push_main FILE CONTENT: a new commit on origin/main made from the main checkout.
push_main() {
  echo "$2" > "$dir/proj/$1"
  git -C "$dir/proj" add "$1"
  git -C "$dir/proj" commit -q -m "add $1"
  git -C "$dir/proj" push -q origin main
}

# new: a branch off a fresh origin/main, in the shared worktrees dir.
wt new alpha feat/alpha
check "new creates the worktree" test "$code" -eq 0 -a -d "$wts/alpha"
check "new checks out the branch" test "$(git -C "$wts/alpha" symbolic-ref --short HEAD)" = feat/alpha
wt new alpha feat/other
check "new refuses an existing worktree path" test "$code" -ne 0
wt new alpha
check "new without a branch is a usage error" test "$code" -ne 0

echo staged > "$wts/alpha/staged.txt"
git -C "$wts/alpha" add staged.txt
wt role alpha review
check "role creates alpha-review" test "$code" -eq 0 -a -d "$wts/alpha-review"
check "role is detached" test -z "$(git -C "$wts/alpha-review" symbolic-ref -q HEAD || true)"
check "role carries the staged diff" test "$(cat "$wts/alpha-review/staged.txt")" = staged
wt role nosuch review
check "role of a missing worktree fails" test "$code" -ne 0

wt list
check "list shows the worktrees" has "$wts/alpha-review"
check "list marks a dirty worktree" bash -c 'grep -E "alpha .*dirty" <<<"$1" >/dev/null' _ "$out"
check "list marks a worktree whose content is on main" bash -c 'grep -E "alpha-review .*landed" <<<"$1" >/dev/null' _ "$out"

wt clean alpha-review
check "a role tree still holding the staged diff is refused" has "--save-dirty"
git -C "$wts/alpha" reset -q
rm "$wts/alpha/staged.txt"
git -C "$wts/alpha-review" reset -q
rm "$wts/alpha-review/staged.txt"
wt clean alpha-review
check "dry run succeeds" test "$code" -eq 0
check "dry run says so" has "dry run"
check "dry run removes nothing" exists "$wts/alpha-review"

wt clean alpha-review --apply
check "apply removes a landed clean worktree" test "$code" -eq 0 -a ! -e "$wts/alpha-review"
wt clean alpha --apply
check "apply removes the branch worktree too" absent "$wts/alpha"
check "apply keeps the local branch" bash -c 'git -C "$1" rev-parse --verify -q refs/heads/feat/alpha >/dev/null' _ "$dir/proj"

wt new dirty feat/dirty
echo changed >> "$wts/dirty/a.txt"
wt clean dirty --apply
check "dirty tree without --save-dirty is refused" test "$code" -ne 0
check "dirty refusal names --save-dirty" has "--save-dirty"
check "dirty tree is still there" exists "$wts/dirty"
check "no patch was written by the refusal" absent "$wts/_removed-patches"

wt clean dirty --save-dirty
check "save-dirty dry run says it would save" has "Would save local changes"
check "save-dirty dry run keeps the tree" exists "$wts/dirty"
check "save-dirty dry run writes no patch" absent "$wts/_removed-patches"

wt clean dirty --save-dirty --apply
check "save-dirty apply succeeds" test "$code" -eq 0
check "save-dirty apply removes the tree" absent "$wts/dirty"
patch="$(find "$wts/_removed-patches" -name 'dirty-*.patch' | head -n 1)"
check "the patch holds the local change" grep -q '^+changed' "$patch"
check "the base commit is recorded" test -s "${patch%.patch}.base"

# The owner's own diff settings must not decide what a patch holds.
printf '#!/bin/sh\necho useless\n' >"$dir/ext-diff"
printf '#!/bin/sh\ntr a-z A-Z <"$1"\n' >"$dir/upper"
chmod +x "$dir/ext-diff" "$dir/upper"
mkdir -p "$dir/proj/.git/info"
for setting in "diff.external $dir/ext-diff" "diff.up.textconv $dir/upper" "color.ui always" "color.diff always" \
  "diff.noprefix true" "diff.srcPrefix x/y/" "diff.dstPrefix x/y/" "diff.context 0"; do
  key="${setting%% *}"
  git -C "$dir/proj" config "$key" "${setting#* }"
  echo 'a.txt diff=up' >"$dir/proj/.git/info/attributes"
  wt new "$key" "feat/$key"
  echo changed >>"$wts/$key/a.txt"
  git -C "$wts/$key" add a.txt
  wt role "$key" copy
  check "with $key set, a role still gets the staged change" grep -qx changed "$wts/$key-copy/a.txt"
  wt clean "$key" --save-dirty --apply
  patch="$(find "$wts/_removed-patches" -name "$key-*.patch" | head -n 1)"
  check "with $key set, the patch still holds the local change" grep -q '^+changed' "$patch"
  # The copy has the change, so a patch that can be taken back out of it can be applied.
  check "with $key set, the patch can be applied" git -C "$wts/$key-copy" apply --check -R "$patch"
  git -C "$dir/proj" worktree remove --force "$wts/$key-copy"
  git -C "$dir/proj" config --unset "$key"
  rm "$dir/proj/.git/info/attributes"
done

wt new untracked feat/untracked
echo x > "$wts/untracked/new.txt"
wt clean untracked --apply
check "untracked files are refused" test "$code" -ne 0
check "untracked refusal lists the file" has "new.txt"
check "untracked tree is still there" exists "$wts/untracked"
rm "$wts/untracked/new.txt"
wt clean untracked --apply
check "removed once the untracked file is gone" absent "$wts/untracked"

wt new unlanded feat/unlanded
echo unique > "$wts/unlanded/unique.txt"
git -C "$wts/unlanded" add unique.txt
git -C "$wts/unlanded" commit -q -m unique
wt clean unlanded --apply
check "unlanded work is refused" test "$code" -ne 0
check "unlanded refusal says why" has "not on origin/main"
check "unlanded tree is still there" exists "$wts/unlanded"
# ... until the same content lands by another commit (a squash merge).
push_main unique.txt unique
wt clean unlanded --apply
check "a squash-landed branch is cleaned" test "$code" -eq 0 -a ! -e "$wts/unlanded"

# clean: a role checkout of a pushed, unmerged branch is cleaned; its commit lives on the branch.
wt new rolepush feat/rolepush
echo pushed > "$wts/rolepush/pushed.txt"
git -C "$wts/rolepush" add pushed.txt
git -C "$wts/rolepush" commit -q -m pushed
git -C "$wts/rolepush" push -q origin feat/rolepush
wt role rolepush grade
wt clean rolepush-grade --apply
check "a role checkout of a pushed unmerged branch is cleaned" test "$code" -eq 0 -a ! -e "$wts/rolepush-grade"
check "the role clean removed the checkout" has "Removed"
# ... and a role checkout of a local-only branch too (the local branch holds the commit).
wt new rolelocal feat/rolelocal
echo local > "$wts/rolelocal/local.txt"
git -C "$wts/rolelocal" add local.txt
git -C "$wts/rolelocal" commit -q -m local
wt role rolelocal review
wt clean rolelocal-review --apply
check "a role checkout of a local branch is cleaned" test "$code" -eq 0 -a ! -e "$wts/rolelocal-review"

wt new orphan feat/orphan
git -C "$wts/orphan" checkout -q --detach
echo orphan > "$wts/orphan/orphan.txt"
git -C "$wts/orphan" add orphan.txt
git -C "$wts/orphan" commit -q -m orphan
wt clean orphan --apply
check "a detached commit on no ref is refused" test "$code" -ne 0
check "the orphan refusal says why" has "is on no branch"
check "the orphan tree is still there" exists "$wts/orphan"

wt new busy feat/busy
wt new idle feat/idle
(cd "$wts/busy" && exec sleep 120) &
bg_pids+=("$!")
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  grep -qx "n$wts/busy" <<<"$(lsof -nP -d cwd -Fn 2>/dev/null)" && break
  sleep 0.2
done
wt clean busy idle --apply
check "a live process makes clean exit non-zero" test "$code" -ne 0
check "the live process is named in the refusal" has "A process is running in $wts/busy"
check "the busy tree is kept" exists "$wts/busy"
check "the other tree is still cleaned" absent "$wts/idle"
wt list
check "list marks the busy tree ACTIVE" bash -c 'grep -E "busy .*ACTIVE" <<<"$1" >/dev/null' _ "$out"
kill "${bg_pids[0]}" 2>/dev/null || true
wait "${bg_pids[0]}" 2>/dev/null || true
wt clean busy --apply
check "the busy tree is cleaned once the process is gone" absent "$wts/busy"

wt clean "$dir/proj" --apply
check "the main checkout is never cleaned" test "$code" -ne 0 -a -d "$dir/proj/.git"
wt new install-main feat/install
wt clean install-main --apply
check "install-main is never cleaned" test "$code" -ne 0 -a -d "$wts/install-main"
mkdir "$wts/not-a-worktree"
wt clean not-a-worktree --apply
check "an unregistered directory is refused" test "$code" -ne 0 -a -d "$wts/not-a-worktree"
check "an unregistered refusal says why" has "Not a registered worktree"
wt clean
check "clean without names is a usage error" test "$code" -ne 0

wt new locked feat/locked
git -C "$dir/proj" worktree lock "$wts/locked"
wt clean locked --apply
check "a locked worktree is refused" test "$code" -ne 0 -a -d "$wts/locked"
git -C "$dir/proj" worktree unlock "$wts/locked"

CODEX_SANDBOX=seatbelt wt clean locked --apply
check "apply is refused under CODEX_SANDBOX" has "denied inside the Codex sandbox"
check "apply under CODEX_SANDBOX removes nothing" exists "$wts/locked"
git -C "$dir/proj" worktree lock "$wts/locked"
CODEX_SANDBOX=seatbelt wt clean locked
check "a dry run is not blocked by CODEX_SANDBOX" has "Locked"

wt new lsoferr feat/lsoferr
mkdir -p "$dir/fake-lsof-fail" "$dir/fake-lsof-empty" "$dir/fake-awk-fail"
printf '#!/bin/bash\nexit 1\n' > "$dir/fake-lsof-fail/lsof"
printf '#!/bin/bash\nexit 0\n' > "$dir/fake-lsof-empty/lsof"
cat > "$dir/fake-awk-fail/awk" <<'STUB'
#!/bin/bash
[ -z "${TARGET_PATH:-}" ] || exit 2
exec /usr/bin/awk "$@"
STUB
chmod +x "$dir/fake-lsof-fail/lsof" "$dir/fake-lsof-empty/lsof" "$dir/fake-awk-fail/awk"
PATH="$dir/fake-lsof-fail:$PATH" wt clean lsoferr --apply
check "clean fails closed when lsof exits non-zero" test "$code" -ne 0
check "lsof failure diagnostic explains why" has "lsof failed"
check "lsof failure keeps the clean landed worktree" exists "$wts/lsoferr"
PATH="$dir/fake-lsof-empty:$PATH" wt clean lsoferr --apply
check "clean fails closed when lsof prints no cwds" test "$code" -ne 0
check "empty lsof output keeps the worktree" exists "$wts/lsoferr"
PATH="$dir/fake-awk-fail:$PATH" wt clean lsoferr --apply
check "clean fails closed when awk exits with an error status" test "$code" -ne 0
check "awk failure keeps the clean landed worktree" exists "$wts/lsoferr"
PATH="$dir/fake-lsof-fail:$PATH" wt list
check "list still succeeds when lsof fails" test "$code" -eq 0
check "list marks lsof failure instead of claiming idle" bash -c 'grep -E "lsoferr .*lsof-err" <<<"$1" >/dev/null' _ "$out"
PATH="$dir/fake-awk-fail:$PATH" wt list
check "list marks awk failure instead of claiming idle" bash -c 'grep -E "lsoferr .*lsof-err" <<<"$1" >/dev/null' _ "$out"
mkdir -p "$dir/fake-git-fail"
real_git="$(command -v git)"
cat > "$dir/fake-git-fail/git" <<STUB
#!/bin/bash
for arg in "\$@"; do
  [ "\$arg" = for-each-ref ] && exit 1
done
exec "$real_git" "\$@"
STUB
chmod +x "$dir/fake-git-fail/git"
PATH="$dir/fake-git-fail:$PATH" wt clean lsoferr --apply
check "clean fails closed when git for-each-ref fails" test "$code" -ne 0
check "git for-each-ref failure keeps the worktree" exists "$wts/lsoferr"
git -C "$dir/proj" worktree lock --reason "keep me" "$wts/lsoferr"
wt clean lsoferr --apply
check "a locked worktree with a reason is refused" test "$code" -ne 0 -a -d "$wts/lsoferr"
check "a locked worktree with a reason says Locked" has "Locked:"
git -C "$dir/proj" worktree unlock "$wts/lsoferr"
wt clean lsoferr --apply
check "worktree is cleaned once lsof works again" test "$code" -eq 0 -a ! -e "$wts/lsoferr"

# clean & list: resolves symlinked paths with pwd -P so active processes and registered worktrees
# are detected even when the main checkout, BELLHOP_WORKTREES, or the argument traverses a symlink.
ln -s "$wts" "$dir/sym-wts"
ln -s "$dir/proj" "$dir/sym-proj"
wt_sym() {
  code=0
  out="$(cd "$dir/sym-proj" && BELLHOP_WORKTREES="$dir/sym-wts" "$SCRIPT" "$@" 2>&1)" || code=$?
}
wt_sym new symbusy feat/symbusy
check "new works through symlinked checkout and worktrees dir" test "$code" -eq 0 -a -d "$wts/symbusy"
(cd "$dir/sym-wts/symbusy" && exec sleep 120) &
sym_pid=$!
bg_pids+=("$sym_pid")
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  grep -qx "n$wts/symbusy" <<<"$(lsof -nP -d cwd -Fn 2>/dev/null)" && break
  sleep 0.2
done
wt_sym clean symbusy --apply
check "active process in symlinked worktree makes clean fail" test "$code" -ne 0
check "symlinked active refusal says a process is running" has "A process is running in"
check "symlinked active worktree is kept" exists "$wts/symbusy"
wt clean "$dir/sym-wts/symbusy" --apply
check "explicit symlink path to active worktree is also refused" test "$code" -ne 0
check "explicit symlink active worktree is kept" exists "$wts/symbusy"
wt_sym list
check "list from symlinked checkout marks symlinked busy tree ACTIVE" bash -c 'grep -E "symbusy .*ACTIVE" <<<"$1" >/dev/null' _ "$out"
check "list from symlinked checkout still excludes the main checkout" bash -c '! grep -E "^$1 " <<<"$2" >/dev/null' _ "$dir/proj" "$out"
wt_sym clean "$dir/sym-proj" --apply
check "main checkout passed via a symlink is never cleaned" test "$code" -ne 0 -a -d "$dir/proj/.git"
kill "$sym_pid" 2>/dev/null || true
wait "$sym_pid" 2>/dev/null || true
wt_sym clean symbusy --apply
check "symlinked worktree is cleaned once the process exits" test "$code" -eq 0 -a ! -e "$wts/symbusy"

# list and the clean dry run remove nothing, so one lsof snapshot serves every worktree. --apply looks
# again before each removal. The fake reports BUSY_CWD as a cwd, only once BUSY_ONCE_GONE is absent.
mkdir -p "$dir/fake-lsof-script"
cat > "$dir/fake-lsof-script/lsof" <<'STUB'
#!/bin/bash
[ -z "${LSOF_LOG:-}" ] || echo run >>"$LSOF_LOG"
printf 'p1\nfcwd\nn/\n'
if [ -n "${BUSY_CWD:-}" ] && [ ! -e "${BUSY_ONCE_GONE:-/nonexistent}" ]; then
  printf 'p2\nfcwd\nn%s\n' "$BUSY_CWD"
fi
STUB
chmod +x "$dir/fake-lsof-script/lsof"
lsof_log="$dir/lsof.log"
# wt_lsof ARGS... : wt with the scripted lsof, counting its runs.
wt_lsof() {
  rm -f "$lsof_log"
  LSOF_LOG="$lsof_log" PATH="$dir/fake-lsof-script:$PATH" wt "$@"
}
# shellcheck disable=SC2329  # invoked through check
lsof_runs() { [ "$(grep -c run "$lsof_log")" -eq "$1" ]; }
# shellcheck disable=SC2329
row_has() { grep -q " $2" <<<"$(grep -E "/$1 " <<<"$out")"; }
# shellcheck disable=SC2329
count_is() { [ "$(grep -c -- "$1" <<<"$out")" -eq "$2" ]; }
# shellcheck disable=SC2329
every_row_has() { local n; n="$(grep -c . <<<"$out")"; [ "$n" -ge 5 ] && count_is "$1" "$n"; }

for n in act act-two act-three gone-first stays; do wt new "$n" "feat/$n"; done

wt_lsof list
check "list runs lsof exactly once for several worktrees" lsof_runs 1
check "an idle list marks nothing ACTIVE" lacks " ACTIVE"
BUSY_CWD="$wts/act" wt_lsof list
check "ACTIVE is on the busy row" row_has act ACTIVE
check "a busy worktree does not mark one whose name it prefixes" count_is " ACTIVE" 1
BUSY_CWD="$wts/act-two/sub/dir" wt_lsof list
check "a cwd below a worktree marks it ACTIVE" row_has act-two ACTIVE
check "a worktree whose name is a prefix of the busy one stays idle" count_is " ACTIVE" 1

PATH="$dir/fake-lsof-fail:$PATH" wt list
check "a failing lsof marks every row lsof-err" every_row_has " lsof-err"
check "a failing lsof marks no row ACTIVE" lacks " ACTIVE"
PATH="$dir/fake-lsof-empty:$PATH" wt list
check "an empty lsof marks every row lsof-err" every_row_has " lsof-err"
check "an empty lsof marks no row ACTIVE" lacks " ACTIVE"
mkdir -p "$dir/fake-lsof-partial"
printf '#!/bin/bash\nprintf "p1\\nfcwd\\nn/\\n"\nexit 1\n' > "$dir/fake-lsof-partial/lsof"
chmod +x "$dir/fake-lsof-partial/lsof"
PATH="$dir/fake-lsof-partial:$PATH" wt list
check "a failing lsof that printed cwds still marks every row lsof-err" every_row_has " lsof-err"

listed="$(git -C "$dir/proj" worktree list --porcelain | sed -n 's/^worktree //p' | grep -vxF "$dir/proj")"
wt_lsof list
check "list keeps git's worktree order" test "$(awk '{print $1}' <<<"$out")" = "$listed"

# The git commands of a row run inside its worktree, so the snapshot comes before all of them.
mkdir -p "$dir/fake-order"
printf '#!/bin/bash\necho lsof >>"$ORDER_LOG"\nprintf "p1\\nfcwd\\nn/\\n"\n' >"$dir/fake-order/lsof"
printf '#!/bin/bash\n[ "${1:-}" != -C ] || [ "$2" = "%s" ] || echo row >>"$ORDER_LOG"\nexec "%s" "$@"\n' "$dir/proj" "$real_git" >"$dir/fake-order/git"
chmod +x "$dir/fake-order/lsof" "$dir/fake-order/git"
ORDER_LOG="$dir/order.log" PATH="$dir/fake-order:$PATH" wt list
check "list takes its snapshot before any row" test "$(head -n 1 "$dir/order.log")" = lsof
check "the rows' git commands were logged" grep -qx row "$dir/order.log"

wt_lsof clean act act-two act-three
check "a multi-name dry run succeeds" test "$code" -eq 0
check "a dry run verifies every name" count_is "^Verified " 3
check "a multi-name dry run runs lsof exactly once" lsof_runs 1
BUSY_CWD="$wts/act-two" wt_lsof clean act act-two act-three
check "a dry run refuses the busy name" has "A process is running in $wts/act-two"
check "a dry run refuses only the busy name" has "1 of 3 not cleaned"
PATH="$dir/fake-lsof-fail:$PATH" wt clean act act-two
check "a dry run fails closed on every name when lsof fails" count_is "lsof failed" 2
PATH="$dir/fake-lsof-empty:$PATH" wt clean act act-two
check "a dry run fails closed on every name when lsof prints no cwds" count_is "lsof failed" 2

BUSY_CWD="$wts/stays" BUSY_ONCE_GONE="$wts/gone-first" wt_lsof clean gone-first stays --apply
check "apply removes the earlier, idle worktree" absent "$wts/gone-first"
check "apply refuses one that became active after an earlier name was checked" \
  has "A process is running in $wts/stays"
check "the newly active worktree is kept" exists "$wts/stays"
check "apply runs lsof again for each name" lsof_runs 2

wt new pruned feat/pruned
rm -rf "$wts/pruned"
wt_lsof list
check "a worktree whose directory is gone is listed as prunable" \
  grep -qxF "$(printf '%-60s prunable' "$wts/pruned")" <<<"$out"
check "no other row is listed as prunable" count_is " prunable" 1
git -C "$dir/proj" worktree prune

# A row that cannot be read fails the list, and never borrows another checkout's data. The main checkout, where
# wt runs, is on main and dirty: what `git -C ""` would report.
target="$wts/act"
echo x >"$dir/proj/stray.txt"
# target_row_lacks TEXT...: no line of target's row holds any TEXT.
# shellcheck disable=SC2329  # invoked through check
target_row_lacks() {
  local row text
  row="$(grep "^$target " <<<"$out" || true)"
  for text in "$@"; do case "$row" in *"$text"*) return 1 ;; esac; done
}
# shellcheck disable=SC2329
other_rows_listed() { grep -q "^$wts/stays .*feat/stays" <<<"$out"; }
main_sha="$(git -C "$dir/proj" rev-parse --short HEAD)"

# Fails BROKEN_SUB, with BROKEN_STATUS, when run in BROKEN_DIR.
mkdir -p "$dir/fake-git-broken"
cat >"$dir/fake-git-broken/git" <<STUB
#!/bin/bash
if [ "\${2:-}" = "\$BROKEN_DIR" ]; then
  case " \$* " in *" \$BROKEN_SUB "*) exit "\${BROKEN_STATUS:-128}" ;; esac
fi
exec "$real_git" "\$@"
STUB
chmod +x "$dir/fake-git-broken/git"
# break_git DIR SUB: list with that git command failing there.
break_git() { BROKEN_DIR="$1" BROKEN_SUB="$2" PATH="$dir/fake-git-broken:$PATH" wt_lsof list; }
for sub in "rev-parse --path-format=absolute --git-common-dir" status "rev-parse --short" symbolic-ref "rev-parse --verify --quiet HEAD"; do
  break_git "$target" "$sub"
  check "a failing git $sub fails the list" test "$code" -ne 0
  check "a failing git $sub names the worktree" has "Could not read all of $target"
  check "a failing git $sub still lists the other rows" other_rows_listed
done
break_git "$dir/proj" merge-tree
check "a failing git merge-tree fails the list" test "$code" -ne 0
check "a failing git merge-tree marks no row landed" lacks " landed"
break_git "$dir/proj" 'rev-parse --verify --quiet origin/main^{tree}'
check "an unreadable origin/main tree fails the list" test "$code" -ne 0
check "an unreadable origin/main tree marks no row landed" lacks " landed"

# BASH_ENV puts a pwd in the script's shell that fails, or says nothing, inside the target.
printf 'pwd() { case "$PWD" in "%s") return "$PWD_STATUS" ;; esac; builtin pwd "$@"; }\n' "$target" >"$dir/pwd-env.sh"
for status in 1 0; do
  PWD_STATUS="$status" BASH_ENV="$dir/pwd-env.sh" wt_lsof list
  check "a pwd that returns $status with no path fails the list" test "$code" -ne 0
  check "a pwd that returns $status names the worktree" has "Could not resolve path: $target"
  rows="$(cd "$dir/proj" && PWD_STATUS="$status" BASH_ENV="$dir/pwd-env.sh" "$SCRIPT" list 2>/dev/null)" || true
  check "a pwd that returns $status still gives the worktree a row on stdout" \
    grep -qxF "$(printf '%-60s %s %-32s%s' "$target" "" "(detached)" " lsof-err")" <<<"$rows"
  check "a pwd that returns $status shows no other checkout's data" target_row_lacks "$main_sha" " main " dirty
  check "a pwd that returns $status still lists the other rows" other_rows_listed
done
rm "$dir/proj/stray.txt"

# A worktree that lost its .git is listed bare and the list goes on, even inside another checkout.
git -C "$dir/proj" worktree add -q -b feat/nested "$dir/proj/nested" origin/main
rm "$dir/proj/nested/.git" "$wts/act-three/.git"
wt_lsof list
check "a broken worktree does not fail the list" test "$code" -eq 0
check "a broken worktree gets a bare row" \
  grep -qxF "$(printf '%-60s %s %-32s%s' "$wts/act-three" "" "(detached)" "")" <<<"$out"
check "a broken worktree inside a checkout does not show that checkout's data" \
  grep -qxF "$(printf '%-60s %s %-32s%s' "$dir/proj/nested" "" "(detached)" "")" <<<"$out"
mkdir "$dir/proj/nested/.git"
git init -q "$wts/act-three"
wt_lsof list
check "an empty .git folder does not show the outer checkout's data" \
  grep -qxF "$(printf '%-60s %s %-32s%s' "$dir/proj/nested" "" "(detached)" "")" <<<"$out"
check "a clone in a worktree's place is not shown as that worktree" \
  grep -qxF "$(printf '%-60s %s %-32s%s' "$wts/act-three" "" "(detached)" "")" <<<"$out"
# The second clone is beside .git in the main checkout.
for clone in "$dir/other-clone" "$dir/proj/mirror.git"; do
  rm -rf "$wts/act-three"
  git clone -q --bare "$dir/proj" "$clone"
  git -C "$clone" worktree add -q -b feat/foreign "$wts/act-three"
  wt_lsof list
  check "a worktree of $(basename "$clone") in a worktree's place is not shown as that worktree" \
    grep -qxF "$(printf '%-60s %s %-32s%s' "$wts/act-three" "" "(detached)" "")" <<<"$out"
done
rm -rf "$dir/proj/nested" "$wts/act-three" "$dir/other-clone" "$dir/proj/mirror.git"
git -C "$dir/proj" worktree prune

GIT_DIR="$dir/proj/.git/worktrees/act" wt_lsof list
check "a git hook's GIT_DIR does not change the other rows" other_rows_listed
wt_lsof list
plain="$out"
for var in "GIT_INDEX_FILE=$dir/no-index" "GIT_WORK_TREE=$dir/proj"; do
  export "${var?}"
  wt_lsof list
  check "a git hook's ${var%%=*} does not change the list" test "$out" = "$plain"
  wt clean act-two
  check "a git hook's ${var%%=*} does not change what clean says" has "Verified $wts/act-two"
  unset "${var%%=*}"
done
if [ "$dir/PROJ" -ef "$dir/proj" ]; then
  gitfile="$(cat "$target/.git")"
  echo "gitdir: $dir/PROJ/.git/worktrees/act" >"$target/.git"
  wt_lsof list
  check "a worktree that spells the checkout in another case keeps its row" row_has act feat/act
  code=0
  out="$(cd "$target" && "$SCRIPT" list 2>&1)" || code=$?
  check "a list from that worktree has its row" row_has act feat/act
  check "a list from that worktree has no row for the main checkout" bash -c '! grep -i "^$2 " <<<"$1" >/dev/null' _ "$out" "$dir/proj"
  code=0
  out="$(cd "$target" && "$SCRIPT" clean "$dir/proj" 2>&1)" || code=$?
  check "a clean from that worktree refuses the main checkout" has "Never cleaned: $dir/proj"
  printf '%s\n' "$gitfile" >"$target/.git"
fi

# A conflict, no common history and no commit yet are answers, not failures.
git -C "$wts/act" checkout -q --orphan feat/unborn
wt_lsof list
check "a worktree with no commit yet does not fail the list" test "$code" -eq 0
check "a worktree with no commit yet is not landed" target_row_lacks landed
git -C "$wts/act" commit -q -m unrelated
echo theirs >"$wts/act-two/clash.txt"
git -C "$wts/act-two" add clash.txt
git -C "$wts/act-two" commit -q -m theirs
push_main clash.txt ours
wt_lsof list
check "unrelated and conflicting histories do not fail the list" test "$code" -eq 0
check "an unrelated history is not landed" target_row_lacks landed
check "a conflicting history is not landed" \
  bash -c '! grep -E "/act-two .*landed" <<<"$1" >/dev/null' _ "$out"

# Idle is only what awk says. A silent awk, whatever its status, is not idle.
wt new mute feat/mute
for status in 0 1; do
  mkdir -p "$dir/fake-awk-mute-$status"
  printf '#!/bin/bash\n[ -z "${TARGET_PATH:-}" ] || exit %s\nexec /usr/bin/awk "$@"\n' "$status" >"$dir/fake-awk-mute-$status/awk"
  chmod +x "$dir/fake-awk-mute-$status/awk"
  PATH="$dir/fake-awk-mute-$status:$PATH" wt clean mute --apply
  check "clean refuses when awk says nothing and exits $status" has "Could not check active processes"
  check "the worktree is kept when awk says nothing and exits $status" exists "$wts/mute"
  PATH="$dir/fake-awk-mute-$status:$PATH" wt list
  check "list does not call it idle when awk exits $status" \
    bash -c 'grep -E "/mute .*lsof-err" <<<"$1" >/dev/null' _ "$out"
done

# bash 3.2 keeps here-strings in files, in a system folder whatever TMPDIR says. The sandbox refuses those files.
no_heredocs='(version 1)(allow default)(deny file-write* (regex #"/sh-thd-[0-9]+$"))'
# A sandbox cannot start another one, so these cases are skipped inside one, but never on the hosted runner.
# Status 71 is that refusal; a broken profile has another one and must fail the cases.
boxed=0
sandbox-exec -p "$no_heredocs" /usr/bin/true 2>/dev/null || boxed=$?
if [ "${GITHUB_ACTIONS:-}" != true ] && [ "$boxed" -eq 71 ]; then
  echo "SKIP the cases with no temporary files: sandbox-exec is refused here"
else
  no_tmp() { # ARGS...: worktree.sh under /bin/bash with no temporary files to be had.
    code=0
    out="$(cd "$dir/proj" && TMPDIR="$dir/ro-tmp" sandbox-exec -p "$no_heredocs" /bin/bash "$SCRIPT" "$@" 2>&1)" ||
      code=$?
  }
  mkdir "$dir/ro-tmp"
  chmod 555 "$dir/ro-tmp"
  out="$(sandbox-exec -p "$no_heredocs" /bin/bash -c 'cat <<<x' 2>&1)" || true
  check "the sandbox breaks a bash 3.2 here-string" has "cannot create temp file"
  (cd "$wts/mute" && exec sleep 120) &
  mute_pid=$!
  bg_pids+=("$mute_pid")
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    grep -qx "n$wts/mute" <<<"$(lsof -nP -d cwd -Fn 2>/dev/null)" && break
    sleep 0.2
  done
  no_tmp clean mute --apply
  check "with no temporary files, a live process makes clean refuse" has "A process is running in $wts/mute"
  check "with no temporary files, the busy tree is kept" exists "$wts/mute"
  no_tmp list
  check "with no temporary files, list marks the busy tree ACTIVE" \
    bash -c 'grep -E "/mute .*ACTIVE" <<<"$1" >/dev/null' _ "$out"
  kill "$mute_pid" 2>/dev/null || true
  wait "$mute_pid" 2>/dev/null || true
  no_tmp clean mute --apply
  check "with no temporary files, an idle worktree is still removed" test "$code" -eq 0 -a ! -e "$wts/mute"
fi

wt bogus
check "an unknown subcommand is a usage error" test "$code" -eq 2

[ "$fail" -eq 0 ] && echo "worktree tests passed"
exit "$fail"
