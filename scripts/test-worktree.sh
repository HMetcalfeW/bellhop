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

# role: a detached copy that carries the staged diff.
echo staged > "$wts/alpha/staged.txt"
git -C "$wts/alpha" add staged.txt
wt role alpha review
check "role creates alpha-review" test "$code" -eq 0 -a -d "$wts/alpha-review"
check "role is detached" test -z "$(git -C "$wts/alpha-review" symbolic-ref -q HEAD || true)"
check "role carries the staged diff" test "$(cat "$wts/alpha-review/staged.txt")" = staged
wt role nosuch review
check "role of a missing worktree fails" test "$code" -ne 0

# list: states.
wt list
check "list shows the worktrees" has "$wts/alpha-review"
check "list marks a dirty worktree" bash -c 'grep -E "alpha .*dirty" <<<"$1" >/dev/null' _ "$out"
check "list marks a worktree whose content is on main" bash -c 'grep -E "alpha-review .*landed" <<<"$1" >/dev/null' _ "$out"

# clean: a dry run removes nothing.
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
# clean: --apply removes it, keeps the branch.
wt clean alpha-review --apply
check "apply removes a landed clean worktree" test "$code" -eq 0 -a ! -e "$wts/alpha-review"
wt clean alpha --apply
check "apply removes the branch worktree too" absent "$wts/alpha"
check "apply keeps the local branch" bash -c 'git -C "$1" rev-parse --verify -q refs/heads/feat/alpha >/dev/null' _ "$dir/proj"

# clean: a dirty tree is refused without --save-dirty, and kept.
wt new dirty feat/dirty
echo changed >> "$wts/dirty/a.txt"
wt clean dirty --apply
check "dirty tree without --save-dirty is refused" test "$code" -ne 0
check "dirty refusal names --save-dirty" has "--save-dirty"
check "dirty tree is still there" exists "$wts/dirty"
check "no patch was written by the refusal" absent "$wts/_removed-patches"
# clean: --save-dirty without --apply writes nothing.
wt clean dirty --save-dirty
check "save-dirty dry run says it would save" has "Would save local changes"
check "save-dirty dry run keeps the tree" exists "$wts/dirty"
check "save-dirty dry run writes no patch" absent "$wts/_removed-patches"
# clean: --save-dirty --apply saves the patch first, then removes.
wt clean dirty --save-dirty --apply
check "save-dirty apply succeeds" test "$code" -eq 0
check "save-dirty apply removes the tree" absent "$wts/dirty"
patch="$(find "$wts/_removed-patches" -name 'dirty-*.patch' | head -n 1)"
check "the patch holds the local change" grep -q '^+changed' "$patch"
check "the base commit is recorded" test -s "${patch%.patch}.base"

# clean: untracked files are refused.
wt new untracked feat/untracked
echo x > "$wts/untracked/new.txt"
wt clean untracked --apply
check "untracked files are refused" test "$code" -ne 0
check "untracked refusal lists the file" has "new.txt"
check "untracked tree is still there" exists "$wts/untracked"
rm "$wts/untracked/new.txt"
wt clean untracked --apply
check "removed once the untracked file is gone" absent "$wts/untracked"

# clean: a HEAD whose content is not on origin/main is refused.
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
# ... but a detached commit that no ref contains is refused.
wt new orphan feat/orphan
git -C "$wts/orphan" checkout -q --detach
echo orphan > "$wts/orphan/orphan.txt"
git -C "$wts/orphan" add orphan.txt
git -C "$wts/orphan" commit -q -m orphan
wt clean orphan --apply
check "a detached commit on no ref is refused" test "$code" -ne 0
check "the orphan refusal says why" has "is on no branch"
check "the orphan tree is still there" exists "$wts/orphan"

# clean: skips a tree with a live process in it, and still cleans the others.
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

# clean: never the main checkout, the install worktree, or an unregistered path.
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

# clean: a locked worktree is refused.
wt new locked feat/locked
git -C "$dir/proj" worktree lock "$wts/locked"
wt clean locked --apply
check "a locked worktree is refused" test "$code" -ne 0 -a -d "$wts/locked"
git -C "$dir/proj" worktree unlock "$wts/locked"

# clean: --apply is refused inside the Codex sandbox, the dry run is not.
CODEX_SANDBOX=seatbelt wt clean locked --apply
check "apply is refused under CODEX_SANDBOX" has "denied inside the Codex sandbox"
check "apply under CODEX_SANDBOX removes nothing" exists "$wts/locked"
git -C "$dir/proj" worktree lock "$wts/locked"
CODEX_SANDBOX=seatbelt wt clean locked
check "a dry run is not blocked by CODEX_SANDBOX" has "Locked"

# clean: fails closed when lsof exits non-zero, prints nothing, or awk exits with an error (>1).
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

wt bogus
check "an unknown subcommand is a usage error" test "$code" -eq 2

[ "$fail" -eq 0 ] && echo "worktree tests passed"
exit "$fail"
