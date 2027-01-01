# shellcheck shell=bash
# Sourced by the test suites. macOS scans a newly written executable the first time it runs, and every process
# on the Mac shares that queue, so on a busy one a new fake can take longer to start than a test allows. A
# symlink to a runner that has been scanned already starts without that wait.

LINKED_FAKE_RUNNER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-fake-runner"
# A checkout's runner is itself new to macOS until it has run once. Wait for that here, outside any limit a
# suite puts on a fake. The runner has no text of its own, so there is nothing else to run.
"$LINKED_FAKE_RUNNER" 2>/dev/null || :

# link_fakes FILE...: use in place of `chmod +x`. Each `#!/bin/bash` script FILE becomes a symlink to the
# runner, with its text in FILE.body. Any other file is only made executable, since the runner is bash and
# takes no options from a first line. Remove a linked fake before writing it again.
link_fakes() {
  local file first
  # A write to a linked fake follows the link. Read-only, the runner makes that write fail instead of
  # replacing what every fake runs.
  [ ! -w "$LINKED_FAKE_RUNNER" ] || chmod a-w "$LINKED_FAKE_RUNNER" || return
  for file; do
    # A glob over a directory of fakes also names what earlier calls made there.
    case "$file" in *.body) continue ;; esac
    [ ! -L "$file" ] || continue
    first=""
    [ ! -f "$file" ] || IFS= read -r first < "$file" || true
    if [ "$first" != '#!/bin/bash' ]; then
      chmod +x "$file" || return
      continue
    fi
    mv -f "$file" "$file.body" && chmod a-x "$file.body" && ln -s "$LINKED_FAKE_RUNNER" "$file" || return
  done
}
