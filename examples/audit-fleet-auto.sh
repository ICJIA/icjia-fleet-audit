#!/usr/bin/env bash
# ============================================================================
#  audit-fleet-auto.sh — non-interactive wrapper around audit-fleet.sh
#                       plus the v1.8.0 references pipeline + web-rollup
# ============================================================================
#
#  WHY THIS EXISTS
#    audit-fleet.sh asks two interactive questions per run:
#      1. "Proceed with audit of N server(s)? [y/N]:"   (fleet-level confirm)
#      2. "Choice:"  for each server                     (audit-remote config
#         review — accept with Enter, edit with 1-7, abort with q)
#    A plain `echo y | ./audit-fleet.sh` does not work because the SSH calls
#    in the pre-validation loop inherit (and drain) the script's stdin, so the
#    "y" is consumed by the first ssh and `read` later sees EOF — under
#    `set -e` the script aborts silently before printing the prompt.
#
#    This wrapper runs audit-fleet.sh under `expect`, which allocates a pty.
#    With a pty, ssh no longer drains the parent script's stdin, and expect
#    sends an answer to each prompt as it appears.
#
#    v1.8.0: after scan + report finishes, the wrapper also runs the new
#    references pipeline (filecap references → cross-references → web-rollup)
#    so a single fleet refresh produces the deployed bundle with the
#    Referenced column populated. Set SKIP_REFERENCES=1 to opt out of the
#    references step; SKIP_ROLLUP=1 to opt out of the bundle build.
#
#  REQUIREMENTS
#    - expect    (preinstalled on macOS; `apt install expect` on Debian/Ubuntu)
#    - python3   (for parsing sites.json — ships with macOS and most Linux)
#    - audit-fleet.sh, audit-remote.sh, (audit-static.sh) in the same dir
#    - ~/.filecap/sites.json  (or a sites.json the inner script can auto-find)
#
#  USAGE
#    ./audit-fleet-auto.sh                # full pipeline (scan → references → audits → rollup → deploy)
#    AUDIT_HTML=0 ./audit-fleet-auto.sh   # skip HTML report generation
#    SKIP_VERSION_CHECK=0 ./audit-fleet-auto.sh   # keep the npm version check
#    SKIP_SCAN=1 ./audit-fleet-auto.sh            # reuse existing scans (resume after a failed later stage)
#    SKIP_REFERENCES=1 ./audit-fleet-auto.sh      # skip references + cross-references
#    SKIP_AUDITS=1 ./audit-fleet-auto.sh          # skip the PDF accessibility scoring (v1.9.0)
#    SKIP_ROLLUP=1 ./audit-fleet-auto.sh          # skip web-rollup bundle build
#    SKIP_SITE_AUDIT=1 ./audit-fleet-auto.sh      # skip the website accessibility scoring (v1.35.0)
#    FILECAP_NO_DEPLOY=1 ./audit-fleet-auto.sh    # build but don't deploy to Netlify
#    FILECAP_AUDITS_FORCE=1 ./audit-fleet-auto.sh  # re-score every PDF fresh (skip caches)
#
#  EXIT CODE
#    Mirrors audit-fleet.sh's exit code if scan fails; otherwise reflects
#    references / rollup outcome. Non-zero on any step's failure.
# ============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AUDIT_FLEET_PATH="${SCRIPT_DIR}/audit-fleet.sh"
SITES_JSON="${SITES_JSON:-${HOME}/.filecap/sites.json}"
AUDITS_BASE="${AUDITS_BASE:-${HOME}/filecap-audits}"

# ── filecap CLI ────────────────────────────────────────────────────────────────
# The @icjia/filecap npm package is deprecated — filecap is git-only now. Run
# the CLI from this checkout (these scripts live in examples/, so bin/filecap.js
# is one directory up) instead of `npx @icjia/filecap@latest`.
FILECAP_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/bin/filecap.js"
if [[ ! -f "$FILECAP_BIN" ]]; then
  echo "ERROR: filecap CLI not found at $FILECAP_BIN" >&2
  echo "       Run this script from inside a icjia-fleet-audit checkout." >&2
  exit 1
fi

if ! command -v expect >/dev/null 2>&1; then
  echo "ERROR: 'expect' is required but not installed." >&2
  echo "       macOS:  brew install expect" >&2
  echo "       Debian: sudo apt install expect" >&2
  exit 1
fi

if [[ ! -r "$AUDIT_FLEET_PATH" ]]; then
  echo "ERROR: cannot find audit-fleet.sh at $AUDIT_FLEET_PATH" >&2
  exit 1
fi

# v1.39.0: fail fast on a bad roster path, BEFORE any work. A missing file
# used to silently bare-spawn audit-fleet.sh (which auto-detects the DEFAULT
# roster — wrong fleet scanned); a non-.json name used to fall into
# audit-fleet.sh's legacy CSV branch (the JSON roster parsed as CSV).
if [[ ! -f "$SITES_JSON" ]]; then
  echo "ERROR: sites roster not found: $SITES_JSON" >&2
  echo "       Set SITES_JSON to an existing .json roster (default: ~/.filecap/sites.json)." >&2
  exit 1
fi
if [[ "$SITES_JSON" != *.json ]]; then
  echo "ERROR: sites roster must be a .json file: $SITES_JSON" >&2
  echo "       (audit-fleet.sh treats a non-.json roster as its legacy CSV format)" >&2
  exit 1
fi

export AUDIT_FLEET_PATH
export SITES_JSON
# v1.39.0: steer the spawned filecap children (references / cross-references /
# site-audit / web-rollup) to the same roster the shell stages use. An
# explicit FILECAP_SITES_FILE from the caller still wins (run-full-audit.sh
# exports both, pointed at the same file).
export FILECAP_SITES_FILE="${FILECAP_SITES_FILE:-$SITES_JSON}"
export SKIP_VERSION_CHECK="${SKIP_VERSION_CHECK:-1}"
export AUDIT_HTML="${AUDIT_HTML:-1}"

# ────────────────────────────────────────────────────────────────────────────
#  Stage 1: scan + report (existing expect-driven audit-fleet.sh)
#
#  v1.41.0 — SKIP_SCAN=1 reuses the scans already sitting in
#  <AUDITS_BASE>/<site>/latest/ instead of re-rsyncing the fleet. This is the
#  resume point: when a later stage dies (the audit stage is network-bound for
#  hours against a 500-req/hour limiter, so it is by far the likeliest to be
#  interrupted), re-running the whole pipeline would re-scan every host and
#  repoint every latest/ for no benefit. Skipping straight to the enrichment
#  stages picks up exactly where the run left off.
# ────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_SCAN:-0}" == "1" ]]; then
  echo "[fleet-auto] SKIP_SCAN=1 — reusing existing scans under $AUDITS_BASE/*/latest/"
  FLEET_EXIT=0
else
expect <<'EXPECT_EOF'
# Allow any single rsync to take as long as it needs (no overall timeout).
set timeout -1
log_user 1

# Forward the sites.json override to audit-fleet.sh as its positional arg,
# so stage 1 scans the same fleet the later stages read. Only when the file
# exists — a bare spawn keeps audit-fleet.sh's own auto-detect/interactive
# behavior for the missing-file case.
if {[info exists env(SITES_JSON)] && [file exists $env(SITES_JSON)]} {
    spawn -noecho bash $env(AUDIT_FLEET_PATH) $env(SITES_JSON)
} else {
    spawn -noecho bash $env(AUDIT_FLEET_PATH)
}

# Every interactive prompt audit-fleet.sh / audit-remote.sh can show during a
# fleet run, with the desired non-interactive answer:
#   - fleet "Proceed with audit of N server(s)? [y/N]:" → y
#   - per-server "Choice:" config review                → Enter (accept)
#   - per-server "Continue anyway? [y/N]:"  (URL HEAD failed) → y
#   - per-server "Proceed anyway? [y/N]:"   (low disk)        → y
expect {
    -re "Proceed with audit of \[0-9]+ server" {
        send -- "y\r"
        exp_continue
    }
    -re "Choice: *$" {
        send -- "\r"
        exp_continue
    }
    -re "Continue anyway\\? \\\[y/N\\]:" {
        send -- "y\r"
        exp_continue
    }
    -re "Proceed anyway\\? \\\[y/N\\]:" {
        send -- "y\r"
        exp_continue
    }
    eof
}

catch wait result
# A signal-killed child reports {pid spawnid 0 0 CHILDKILLED ...}, where
# element 3 is 0 — it must not be used as the exit code. An OS-level wait
# error sets element 2 to -1 (element 3 is then errno, not a status).
if {[llength $result] > 4 && [lindex $result 4] eq "CHILDKILLED"} { exit 143 }
if {[lindex $result 2] == -1} { exit 1 }
exit [lindex $result 3]
EXPECT_EOF
FLEET_EXIT=$?
fi

if [[ $FLEET_EXIT -ne 0 ]]; then
  echo "[fleet-auto] audit-fleet.sh exited with code $FLEET_EXIT — skipping references/rollup" >&2
  exit $FLEET_EXIT
fi

# ────────────────────────────────────────────────────────────────────────────
#  Stage 2 (v1.8.0): references — per-site CMS reference extraction
# ────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_REFERENCES:-0}" == "1" ]]; then
  echo "[fleet-auto] SKIP_REFERENCES=1 — skipping references + cross-references"
else
  if [[ ! -f "$SITES_JSON" ]]; then
    echo "[fleet-auto] WARN: no sites.json at $SITES_JSON; skipping references" >&2
  else
    SIDECARS_DIR="${TMPDIR:-/tmp}/filecap-references-$$"
    mkdir -p "$SIDECARS_DIR"
    trap 'rm -rf "$SIDECARS_DIR"' EXIT

    # Discover sites that have a `references` block in sites.json. Sites
    # without one (e.g. archive-prod, ones whose pipeline hasn't been
    # configured yet) are skipped naturally — cross-references can still
    # resolve their files against sidecars from other sites.
    SITES_WITH_REFS=$(python3 -c "
import json, sys
with open('$SITES_JSON') as f: d = json.load(f)
for s in d.get('sites', []):
    if s.get('references'): print(s['name'])
")

    if [[ -z "$SITES_WITH_REFS" ]]; then
      echo "[fleet-auto] No sites in sites.json have a references block — skipping references"
    else
      echo "[fleet-auto] Stage 2: running 'filecap references' for $(echo "$SITES_WITH_REFS" | wc -l | tr -d ' ') sites (in parallel)"

      # Run references in parallel — each site's references step is
      # independent. Bounded by however many sites have a references block
      # (typically ≤ 11 in the ICJIA fleet). Each one is network-bound to
      # its own Strapi backend so parallelism doesn't contend.
      for site in $SITES_WITH_REFS; do
        (
          if ! node "$FILECAP_BIN" references "$site" \
                 -o "$SIDECARS_DIR/$site.refs.ndjson" >/tmp/filecap-refs-"$site".log 2>&1; then
            echo "[fleet-auto] WARN: references failed for $site (see /tmp/filecap-refs-$site.log)" >&2
            # v1.39.0: stage 1 already repointed latest/ at a FRESH run dir,
            # so with no sidecar this cycle cross-references would mark every
            # file referenced only by this site's pages as an orphan — and
            # those false orphans would deploy. Stale references beat none:
            # fall back to the newest prior run's retained sidecar, feeding
            # cross-references (temp dir) AND retaining it in the current run
            # dir for web-rollup, exactly like the success path does.
            prior_sidecar=""
            prior_ts=""
            for prior_run in "$AUDITS_BASE/$site/runs/"*Z; do
              [[ -d "$prior_run" && -f "$prior_run/references-sidecar.ndjson" ]] || continue
              run_ts="$(basename "$prior_run")"
              if [[ -z "$prior_ts" || "$run_ts" > "$prior_ts" ]]; then
                prior_ts="$run_ts"
                prior_sidecar="$prior_run/references-sidecar.ndjson"
              fi
            done
            if [[ -n "$prior_sidecar" ]] && cp "$prior_sidecar" "$SIDECARS_DIR/$site.refs.ndjson" 2>/dev/null; then
              cp "$prior_sidecar" "$AUDITS_BASE/$site/latest/references-sidecar.ndjson" 2>/dev/null || true
              echo "[fleet-auto] WARN: references failed for $site; reusing stale sidecar from $prior_ts (references may be outdated)" >&2
            else
              echo "[fleet-auto] WARN: no prior references sidecar for $site — reference status unknown this cycle (files referenced only by this site's pages may be misreported as orphans)" >&2
            fi
          else
            # v1.14.x: retain the sidecar in the site's audit dir so web-rollup
            # can merge the full CMS page list into the Page view.
            cp "$SIDECARS_DIR/$site.refs.ndjson" "$AUDITS_BASE/$site/latest/references-sidecar.ndjson" 2>/dev/null || true
            echo "[fleet-auto]   ✓ references $site"
          fi
        ) &
      done
      wait

      # Cross-references: walk every inventory in ~/filecap-audits/ and
      # build entry.references[] from the sidecars. Sites without their
      # own sidecar still get matched against the fleet-wide index, so
      # archive-prod's files pick up references from icjia-agency-prod's
      # meeting attachments, etc.
      SIDECAR_ARGS=()
      for s in "$SIDECARS_DIR"/*.refs.ndjson; do
        [[ -f "$s" ]] && SIDECAR_ARGS+=(-s "$s")
      done

      if [[ ${#SIDECAR_ARGS[@]} -eq 0 ]]; then
        echo "[fleet-auto] No sidecars were produced; skipping cross-references"
      else
        echo "[fleet-auto] Stage 3: running 'filecap cross-references' over $(ls "$AUDITS_BASE"/*/latest/inventory.ndjson 2>/dev/null | wc -l | tr -d ' ') inventories"
        for site_dir in "$AUDITS_BASE"/*/; do
          site=$(basename "$site_dir")
          inv="$site_dir/latest/inventory.ndjson"
          out="$site_dir/latest/inventory.cross-ref.ndjson"
          if [[ -f "$inv" ]]; then
            if node "$FILECAP_BIN" cross-references "$inv" \
                 "${SIDECAR_ARGS[@]}" -o "$out" >/tmp/filecap-xref-"$site".log 2>&1; then
              echo "[fleet-auto]   ✓ cross-references $site"
            else
              echo "[fleet-auto] WARN: cross-references failed for $site" >&2
            fi
          fi
        done
      fi
    fi
  fi
fi

# ────────────────────────────────────────────────────────────────────────────
#  v1.71.0 helpers for the two scoring stages (3.5 and 3.6).
#
#  scoring_sites — the roster names the scoring stages should score: every
#  named site EXCEPT those flagged `excluded: true` (v1.69.0). An excluded
#  site is left out of the published audit, so scoring it only spends the
#  audit server's hourly budget — on 2026-11-04 the excluded archive alone
#  sent ~2,750 requests and pushed the run into hour-long rate-limit waits.
#  Its scan still runs (the roster entry and scan cache stay intact, per
#  v1.69.0); only the scoring is skipped. Notices go to stderr so stdout
#  stays a clean name list.
#
#  surface_waits — passes through only the lines worth seeing live (rate-
#  limit backoffs and the wait-budget notice) from a scoring command whose
#  full output goes to /tmp/filecap-*-<site>.log. Before this, a 25-minute
#  Retry-After wait left the main transcript silent, indistinguishable from
#  a hang.
# ────────────────────────────────────────────────────────────────────────────
scoring_sites() {
  python3 -c "
import json, sys
with open(sys.argv[1]) as f: d = json.load(f)
for s in d.get('sites', []):
    name = s.get('name')
    if not name: continue
    if s.get('excluded') is True:
        why = s.get('excludedReason') or 'excluded in sites.json'
        print(f'[fleet-auto]   - skipping {name}: excluded ({why})', file=sys.stderr)
        continue
    print(name)
" "$SITES_JSON"
}

surface_waits() {
  local site="$1"
  grep --line-buffered -E 'backing off|wait budget exhausted' \
    | sed -u -e "s|^|[fleet-auto]     $site: |"
}

# ────────────────────────────────────────────────────────────────────────────
#  Stage 3.5 (v1.9.0): PDF audits — score every PDF in every augmented
#  inventory via audit.icjia.app's /api/audit-url endpoint. Each PDF gets
#  entry.audit = { score, grade, reportUrl, ... } attached. Other file
#  types (docx, xlsx, pptx, image) pass through unchanged — they have
#  their own remediation checkers inside their authoring apps.
#
#  Local cache at ~/.filecap/audit-cache.json (30-day TTL) means subsequent
#  runs make zero HTTP calls for unchanged files. The first full fleet run
#  is the heavy one; everything after is essentially free.
# ────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_AUDITS:-0}" == "1" ]]; then
  echo "[fleet-auto] SKIP_AUDITS=1 — skipping PDF accessibility scoring"
else
  echo "[fleet-auto] Stage 3.5: running 'filecap audits' over each augmented inventory"
  # v1.9.0+: only audit directories whose name matches a site in
  # sites.json. Older filecap-audits/ dirs (manual test scans, IP-named
  # leftovers from pre-1.6.x audits, etc.) often carry malformed
  # publicUrlBase values that fail the audit step's URL validation and
  # produce dozens of "Unavailable" cells on the deployed bundle.
  # Listing only known sites keeps stale data out without forcing
  # operators to clean up the directory.
  KNOWN_SITES=$(scoring_sites)
  for site in $KNOWN_SITES; do
    site_dir="$AUDITS_BASE/$site"
    [[ -d "$site_dir" ]] || continue
    # Audits step consumes the most-augmented inventory available
    # (cross-ref'd if present, otherwise raw). Output is
    # inventory.audited.ndjson which web-rollup loader prefers.
    inv="$site_dir/latest/inventory.cross-ref.ndjson"
    [[ -f "$inv" ]] || inv="$site_dir/latest/inventory.ndjson"
    out="$site_dir/latest/inventory.audited.ndjson"
    if [[ -f "$inv" ]]; then
      # v1.40.0: FILECAP_AUDITS_FORCE=1 re-scores every PDF fresh (ignores the
      # local cache AND sends force=true so audit.icjia.app bypasses its own).
      # v1.71.0: full output still goes to the per-site log; backoff lines
      # are also echoed live (surface_waits). The exit status is the node
      # command's, not the pipe's.
      node "$FILECAP_BIN" audits "$inv" \
           ${FILECAP_AUDITS_FORCE:+--force} \
           -o "$out" 2>&1 | tee /tmp/filecap-audit-"$site".log | surface_waits "$site"
      if [[ "${PIPESTATUS[0]}" -eq 0 ]]; then
        result=$(tail -1 /tmp/filecap-audit-"$site".log)
        echo "[fleet-auto]   ✓ audits $site: $result"
      else
        echo "[fleet-auto] WARN: audits failed for $site (see /tmp/filecap-audit-$site.log)" >&2
      fi
    fi
  done
fi

# ────────────────────────────────────────────────────────────────────────────
#  Stage 3.6 (v1.35.0): site-audit — score each site's WEB PAGES for
#  accessibility (axe via audit.icjia.app/api/audit-url-page), sitemap-driven
#  and independent of the file/PDF scores. Writes latest/site-audit.json per
#  site (purge-exempt). Shares ~/.filecap/page-audit-cache.json with Stage 3.5,
#  so unchanged pages are free. Sequential per site — the 100/min IP rate limit
#  means parallel sites would only contend.
# ────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_SITE_AUDIT:-0}" == "1" ]]; then
  echo "[fleet-auto] SKIP_SITE_AUDIT=1 — skipping website accessibility scoring"
else
  echo "[fleet-auto] Stage 3.6: running 'filecap site-audit' per site"
  KNOWN_SITES=$(scoring_sites)
  for site in $KNOWN_SITES; do
    site_dir="$AUDITS_BASE/$site"
    [[ -d "$site_dir" ]] || continue
    node "$FILECAP_BIN" site-audit "$site" --sites-file "$SITES_JSON" 2>&1 \
      | tee /tmp/filecap-siteaudit-"$site".log | surface_waits "$site"
    if [[ "${PIPESTATUS[0]}" -eq 0 ]]; then
      result=$(tail -1 /tmp/filecap-siteaudit-"$site".log)
      echo "[fleet-auto]   ✓ site-audit $site: $result"
    else
      echo "[fleet-auto] WARN: site-audit failed for $site (see /tmp/filecap-siteaudit-$site.log)" >&2
    fi
  done
fi

# ────────────────────────────────────────────────────────────────────────────
#  Stage 4: web-rollup — bundle every site into a static-site directory
#  (deploys to Netlify if ~/.filecap/config.json has webRollup.autoDeploy:
#  true and FILECAP_NO_DEPLOY is not set)
# ────────────────────────────────────────────────────────────────────────────
if [[ "${SKIP_ROLLUP:-0}" == "1" ]]; then
  echo "[fleet-auto] SKIP_ROLLUP=1 — skipping web-rollup"
else
  echo "[fleet-auto] Stage 4: running 'filecap web-rollup'"
  if ! node "$FILECAP_BIN" web-rollup; then
    echo "[fleet-auto] ERROR: web-rollup failed" >&2
    exit 1
  fi
  echo "[fleet-auto] ✓ web-rollup complete"
fi

echo "[fleet-auto] Full pipeline complete (scan → references → cross-references → audits → site-audit → rollup)"
exit 0

