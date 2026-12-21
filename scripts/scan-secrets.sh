#!/usr/bin/env bash
# Scan git commits for secrets with gitleaks and explain how to fix a finding.
# Extra arguments go to `gitleaks git`:
#   scripts/scan-secrets.sh --log-opts="origin/main..HEAD"
#   scripts/scan-secrets.sh --pre-commit --staged
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# A distinct exit code separates a finding from gitleaks itself failing, such as on a bad range.
LEAKS_FOUND=2
rc=0
log=$(mktemp)
trap 'rm -f "$log"' EXIT

# The config is named explicitly so that a GITLEAKS_CONFIG in the environment cannot replace it.
for config in .gitleaks.toml .gitleaks-builtin.toml; do
  echo "scan-secrets: scanning with $config" >&2
  scan_rc=0
  gitleaks git --config "$config" --verbose --redact --no-banner --no-color \
    --exit-code "$LEAKS_FOUND" "$@" . 2>"$log" || scan_rc=$?
  cat "$log" >&2

  # gitleaks logs a git error, such as an unknown commit, and still exits 0 having scanned nothing.
  if [ "$scan_rc" -eq 0 ] && grep -q ' ERR ' "$log"; then
    scan_rc=1
  fi
  # A finding outranks a failed scan, because it is the one to act on.
  if [ "$scan_rc" -ne 0 ] && [ "$rc" -ne "$LEAKS_FOUND" ]; then
    rc=$scan_rc
  fi
done

if [ "$rc" -eq "$LEAKS_FOUND" ]; then
  cat >&2 <<'EOF'

=====================================================================
SECRET SCAN FAILED: the findings above look like real credentials or
private data. The File, Line and RuleID of each one say where it is.

If it is REAL: rotate it now. Removing it from the files is not enough.

If it is FAKE, make it look fake:
  Secret stubs in tools/testdata/
    Start every value with "fake" or "test-", such as
    test-db-password. This applies to the decoded value when it is
    base64. "test" and "testtest" also pass.
  Private key stubs in tools/testdata/
    Start the key body with "fakekeydata".
  Everywhere else
    Do not commit a credential, even a fake one. Reference a Secret.
  Email addresses
    Use @example.com.
  IP addresses
    Use a private range or 192.0.2.x, 198.51.100.x or 203.0.113.x.

Every commit is scanned, so a later commit does not clear a finding.
Amend or squash the fix into the commit that added the value.

If the commit is already on main, rewriting your branch cannot clear it.
Ask a maintainer to rotate the credential and then add the finding's
Fingerprint to .gitleaksignore.
=====================================================================
EOF
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo '::error title=Secret scan failed::Fake values in tools/testdata/ must start with "fake" or "test-". If the value is real, rotate it. The end of this log lists every finding and how to fix it.'
  fi
elif [ "$rc" -ne 0 ]; then
  echo "scan-secrets: the scan did not complete (exit $rc); this is not a finding, see the error above" >&2
fi
exit "$rc"
