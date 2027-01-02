# shellcheck shell=bash
# Sourced first by each shell test script that can be. It runs the test again where the macOS kernel refuses
# a signal to any process outside the run, so a wrong pid in the test or in a script under test cannot reach
# the rest of the machine. ps is setuid, which a sandboxed process cannot start, so it runs outside the box.
# There is no box off macOS: the tests that run there run on hosted runners, which are thrown away.
signal_box='(version 1)(allow default)(deny signal)(allow signal (target same-sandbox))'
signal_box="$signal_box"'(allow process-exec (literal "/bin/ps") (with no-sandbox))'
# The exec keeps the process id, so the mark names this process alone: one inherited from elsewhere does not
# match, and no script runs outside the box for it. In a sandbox with other rules, sandbox-exec is refused and
# the test does not run.
if [ "$(uname -s)" = Darwin ] && [ "${BELLHOP_SIGNAL_BOX:-}" != "$$" ]; then
  BELLHOP_SIGNAL_BOX=$$ exec /usr/bin/sandbox-exec -p "$signal_box" "$BASH" "$0" "$@"
fi
