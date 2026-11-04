#!/usr/bin/env bash
# v1.71.0 — probe for the two scoring stages in audit-fleet-auto.sh.
#
# On 2026-11-04 the scoring stages scored the archive even though v1.69.0 had
# taken it out of the published audit (`excluded: true`), and its rate-limit
# waits (15 minutes each) left the main transcript silent for 25 minutes.
# Asserts, against the real script with a stub filecap.js:
#   - an excluded site is never passed to `audits` or `site-audit`, and the
#     skip is announced; a normal site still is
#   - a backoff line printed by the scoring command reaches the transcript
#   - the command's exit status (not the pipe's) still decides ✓ vs WARN
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
REAL_AUTO="$REPO_ROOT/examples/audit-fleet-auto.sh"

FAILED=0
note() { printf '  %s\n' "$*"; }
fail() { printf '  FAIL: %s\n' "$*" >&2; FAILED=1; }
pass() { printf '  ok: %s\n' "$*"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/examples" "$TMP/bin"
cp "$REAL_AUTO" "$TMP/examples/audit-fleet-auto.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/examples/audit-fleet.sh"
chmod +x "$TMP/examples/audit-fleet.sh" "$TMP/examples/audit-fleet-auto.sh"

CALLS="$TMP/calls.log"
# Stub filecap: records each invocation; `audits` prints a backoff line, and
# fails (exit 3) for the site named "failing-site".
cat > "$TMP/bin/filecap.js" <<EOF
const fs = require("node:fs");
const [cmd, arg] = process.argv.slice(2);
fs.appendFileSync("$CALLS", cmd + " " + arg + "\n");
if (cmd === "audits") {
  console.error("[audits] HTTP 429 from https://audit.icjia.app/api/audit-url; backing off 900000ms (15.0 min) (server-directed wait 1/12)");
  console.error("[audits] wrote 1 records -> x (documents: 1 freshly audited, 0 errors, 0 from cache)");
  if (arg.includes("failing-site")) process.exit(3);
}
EOF
echo '{"type":"commonjs"}' > "$TMP/bin/package.json"

cat > "$TMP/sites.json" <<'EOF'
{ "sites": [
  { "name": "kept-site", "siteName": "Kept" },
  { "name": "archive-site", "siteName": "Archive", "excluded": true, "excludedReason": "in flux" },
  { "name": "failing-site", "siteName": "Failing" }
] }
EOF
for s in kept-site archive-site failing-site; do
  mkdir -p "$TMP/audits/$s/latest"
  printf '{}\n' > "$TMP/audits/$s/latest/inventory.cross-ref.ndjson"
done

OUT="$(env SITES_JSON="$TMP/sites.json" AUDITS_BASE="$TMP/audits" \
  SKIP_SCAN=1 SKIP_REFERENCES=1 SKIP_CROSS_REFERENCES=1 SKIP_ROLLUP=1 \
  bash "$TMP/examples/audit-fleet-auto.sh" 2>&1)"

if grep -q "archive-site" "$CALLS"; then
  fail "the excluded site was passed to a scoring command"
  note "calls: $(tr '\n' ';' < "$CALLS")"
else
  pass "excluded site never scored"
fi
if grep -q "^audits .*kept-site" "$CALLS" && grep -q "^site-audit kept-site" "$CALLS"; then
  pass "normal site scored by both stages"
else
  fail "normal site was not scored by both stages"
  note "calls: $(tr '\n' ';' < "$CALLS")"
fi
if printf '%s' "$OUT" | grep -q "skipping archive-site: excluded (in flux)"; then
  pass "skip announced with its reason"
else
  fail "no skip notice for the excluded site"
  note "output was: $OUT"
fi
if printf '%s' "$OUT" | grep -q "\[fleet-auto\]     kept-site: \[audits\] HTTP 429 .*backing off 900000ms (15.0 min)"; then
  pass "backoff line surfaced in the main transcript"
else
  fail "backoff line did not reach the main transcript"
  note "output was: $OUT"
fi
if printf '%s' "$OUT" | grep -q "✓ audits kept-site" \
   && printf '%s' "$OUT" | grep -q "WARN: audits failed for failing-site"; then
  pass "exit status still decides ✓ vs WARN through the pipe"
else
  fail "✓/WARN no longer follows the command's exit status"
  note "output was: $OUT"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "scoring-stages probe FAILED" >&2
  exit 1
fi
echo "scoring-stages probe passed"
