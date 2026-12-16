#!/usr/bin/env bash
# Exercise the actual test dispatcher with fake SwiftPM, Python and shell gates.
set -euo pipefail
cd "$(dirname "$0")/.."

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-test-runner.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/bin" "$dir/scripts"
cp scripts/test.sh "$dir/scripts/test.sh"

cat > "$dir/bin/swift" <<'STUB'
#!/bin/bash
printf '%q ' "$@" >> "$SWIFT_CALLS"
printf '\n' >> "$SWIFT_CALLS"
STUB
cat > "$dir/bin/python3" <<'STUB'
#!/bin/bash
printf 'python3 %s\n' "$*" >> "$SCRIPT_CALLS"
STUB
cat > "$dir/scripts/test-hook.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${0##*/}" >> "$SCRIPT_CALLS"
STUB
chmod +x "$dir/bin/swift" "$dir/bin/python3" "$dir/scripts/test-hook.sh"
for gate in release release-workflow homebrew-cask relaunch build gate worktree install-main test-runner; do
  cp "$dir/scripts/test-hook.sh" "$dir/scripts/test-$gate.sh"
done

run() {
  : > "$dir/swift.calls"
  : > "$dir/script.calls"
  SWIFT_CALLS="$dir/swift.calls" SCRIPT_CALLS="$dir/script.calls" \
    PATH="$dir/bin:$PATH" BELLHOP_SWIFTPM_FLAGS='--disable-sandbox -j 2' \
    bash "$dir/scripts/test.sh" "$@"
}

test_call() {
  local clt=/Library/Developer/CommandLineTools/Library/Developer
  local flags=()
  if [ -d "$clt/Frameworks/Testing.framework" ]; then
    flags=(-Xswiftc -F"$clt/Frameworks"
           -Xlinker -rpath -Xlinker "$clt/Frameworks"
           -Xlinker -rpath -Xlinker "$clt/usr/lib")
  fi
  printf '%q ' test --disable-sandbox -j 2 --no-parallel "$@" ${flags[@]+"${flags[@]}"}
  printf '\n'
}

build_call() {
  printf '%q ' build --disable-sandbox -j 2 --product bellhop-hook
  printf '\n'
}

hook_calls() {
  printf '%s\n' 'python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook' test-hook.sh
}

run
diff -u <(test_call; build_call) "$dir/swift.calls"
diff -u <(hook_calls; printf 'test-%s.sh\n' release release-workflow homebrew-cask relaunch build gate worktree install-main test-runner) "$dir/script.calls"

run unit
diff -u <(test_call) "$dir/swift.calls"
diff -u /dev/null "$dir/script.calls"

run unit --filter 'Alpha test|Beta test'
diff -u <(test_call --filter 'Alpha test|Beta test') "$dir/swift.calls"
diff -u /dev/null "$dir/script.calls"

run hook
diff -u <(build_call) "$dir/swift.calls"
diff -u <(hook_calls) "$dir/script.calls"

echo 'test runner tests passed'
