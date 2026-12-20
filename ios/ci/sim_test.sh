#!/bin/bash
# Installs the simulator build, runs the app's -autotest, saves screenshots + report into $1.
set -uo pipefail
DIAG=${1:-diag}
APP=ios/build/iphonesimulator/YTGrab.app
ID=com.ytgrab.app
mkdir -p "$DIAG"

DEV=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
d = json.load(sys.stdin)["devices"]
phones = [x for rt, xs in d.items() if "iOS" in rt for x in xs if x["name"].startswith("iPhone")]
print(phones[-1]["udid"] if phones else "")')
[ -n "$DEV" ] || { echo "::error::No iPhone simulator found"; exit 1; }
echo "Simulator: $DEV"
xcrun simctl boot "$DEV" 2>/dev/null || true
xcrun simctl bootstatus "$DEV" -b >/dev/null
xcrun simctl ui "$DEV" appearance light 2>/dev/null || true
xcrun simctl install "$DEV" "$APP" || { echo "::error::Simulator install failed"; exit 1; }
xcrun simctl launch --terminate-running-process --stdout="$DIAG/sim-stdout.txt" --stderr="$DIAG/sim-stderr.txt" \
  "$DEV" "$ID" -autotest || { echo "::error::Simulator launch failed"; exit 1; }

sleep 22
xcrun simctl io "$DEV" screenshot "$DIAG/screen-1-lookup.png" >/dev/null 2>&1
DATA=$(xcrun simctl get_app_container "$DEV" "$ID" data)
REPORT="$DATA/Documents/autotest.json"
for i in $(seq 1 120); do
  [ -f "$REPORT" ] && break
  if ! xcrun simctl spawn "$DEV" launchctl list 2>/dev/null | grep -q "$ID"; then
    echo "::error::The app quit during the test (crash?)"; break
  fi
  [ "$i" = 20 ] && xcrun simctl io "$DEV" screenshot "$DIAG/screen-2-working.png" >/dev/null 2>&1
  sleep 5
done
sleep 2
xcrun simctl io "$DEV" screenshot "$DIAG/screen-3-done.png" >/dev/null 2>&1
cp "$REPORT" "$DIAG/autotest.json" 2>/dev/null || echo '{"error": "no report written"}' > "$DIAG/autotest.json"
ls -la "$DATA/Documents" > "$DIAG/sim-documents.txt" 2>&1
find ~/Library/Logs/DiagnosticReports -name 'YTGrab*' -mmin -30 -exec cp {} "$DIAG/" \; 2>/dev/null
cat "$DIAG/autotest.json" | head -c 6000; echo
python3 - "$DIAG/autotest.json" <<'EOF'
import json, sys
r = json.load(open(sys.argv[1]))
if r.get('engine_start_error'):
    print(f"::error::Python did not start in the app: {r['engine_start_error'][:600]}")
if not (r.get('js_selftest') or {}).get('ok'):
    print(f"::error::JavaScriptCore self test failed: {json.dumps(r.get('js_selftest'))[:400]}")
for s in r.get('steps', []):
    lvl = 'notice' if not s.get('error') else 'warning'
    print(f"::{lvl}::Simulator {s['name']}: {s.get('headline')} {s.get('error','')[:300]} files={json.dumps(s.get('files'))[:300]}")
print(f"::notice::Joins: {json.dumps(r.get('joins'))[:500]}")
ok = not r.get('engine_start_error') and (r.get('js_selftest') or {}).get('ok')
open(sys.argv[1] + '.gate', 'w').write('ok' if ok else 'fail')
EOF
