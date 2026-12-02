#!/usr/bin/env bash
# Runs wp.org's Plugin Check against the built release copy inside wp-env and
# fails on any error or warning not listed in bin/plugin-check-allowlist.txt
# (an error only with an explicit ERROR entry there).
# Needs a running wp-env (`npm run env:start`).
set -euo pipefail

cd "$(dirname "$0")/.."

bash bin/build-dist.sh

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

# wp-env activates the .wp-env.json plugins one by one. WP-CLI 3 runs `wp plugin`
# commands in admin context, where WooCommerce's first-run redirect silently ends
# the next activation, Plugin Check's (wp-cli#6477). --context=cli skips
# admin_init, as WP-CLI 2 did.
npx wp-env run cli -- wp plugin activate plugin-check --context=cli >/dev/null

# WP-CLI 2 lifted PHP's memory limit for every command. WP-CLI 3 keeps the CLI
# image's 128M, which the scan outgrows.
results="$(npx wp-env run cli -- wp plugin check romcommerce --context=cli --no-color \
	'--exec=ini_set("memory_limit","-1");' \
	--format=strict-csv --fields=file,line,type,code,message --include-experimental 2>"$log" \
	| grep -vE '^(ℹ|✔)' || true)"

# Without this, a scan that never ran reads as every allowlist entry gone stale.
if ! grep -qE '^(file,line,type,code,message|Success:)' <<<"$results"; then
	echo "::error::wp plugin check printed neither results nor its success line, so the scan didn't run. Output and stderr follow (an early exit in admin context may leave both empty):"
	printf '%s\n' "$results"
	cat "$log"
	exit 1
fi

python3 - "$results" <<'PY'
import csv, io, sys

rows = list(csv.DictReader(io.StringIO(sys.argv[1])))
allowed = {}
for raw in open("bin/plugin-check-allowlist.txt", encoding="utf-8"):
    entry = raw.split("#", 1)[0].strip()
    if entry:
        allowed[entry] = False

failures = []
for row in rows:
    prefix = "ERROR " if row["type"] == "ERROR" else ""
    for key in (f"{prefix}{row['file']},{row['code']}", f"{prefix}*,{row['code']}"):
        if key in allowed:
            allowed[key] = True
            break
    else:
        failures.append(f"{row['type']} {row['file']}:{row['line']} {row['code']}\n    {row['message']}")

stale = [key for key, seen in allowed.items() if not seen]

for failure in failures:
    print(f"::error::{failure}")
for key in stale:
    print(f"::error::Allowlist entry no longer matches anything, remove it: {key}")

accepted = sum(allowed.values())
print(f"Plugin Check: {len(failures)} blocking, {accepted} accepted, {len(stale)} stale allowlist entries.")
sys.exit(1 if failures or stale else 0)
PY
