# Error handling

- **A new executable starts with `set -euo pipefail`.** Drop `-e` only when the program
  reads each exit status as data, as `devbox-compare`, `devbox-pool` and
  `tests/run-tests.sh` do, and say so in a comment. A sourced file such as
  `client/libexec/devbox-config` sets no mode, because it inherits its caller's.
- **Never silently swallow.** A `|| true`, a `2>/dev/null` or an `|| :` gets a comment that
  says why ignoring the failure is right. Without one, a reviewer reads it as a hidden bug.
- **Fail with a message that names the program and the cause.** Follow the `die()` shape in
  `tools/export-client.sh`: `<program>: <what was wrong>` on stderr.
- **Separate "refused" from "broken" in the exit code.** `docs/reference.md` "Exit codes" holds the
  table. A refusal is not a failure, and a caller scripts against the difference.
- **A check that cannot run says "skipped", never "ok".** `devbox doctor` runs every check
  that can run, and names the ones it could not.
- **A silent skip is this repository's recurring failure.** Thousands of tests once skipped and the
  gate stayed green. A test file that prints nothing, or reports 0 assertions, fails.
- **A destructive command fails closed.** `devbox gc` refuses an empty keep-list, because the
  server deletes every workspace that list does not name.
