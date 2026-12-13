#!/usr/bin/env bash
# Simulator build + Maestro flows on iPad simulators. Output of every stage goes to out/log/ (sealed later), never to the
# public job log.
set -uo pipefail
W="$GITHUB_WORKSPACE"
OUT="$W/out"
mkdir -p "$OUT/log"
SUMMARY="$OUT/summary.txt"
: > "$SUMMARY"

stage() { # stage <name> <command...>
  local name="$1"; shift
  local t=$SECONDS
  echo "== $name"
  if "$@" > "$OUT/log/$name.log" 2>&1; then
    echo "   ok ($((SECONDS - t))s)"; echo "$name ok $((SECONDS - t))s" >> "$SUMMARY"
  else
    echo "   FAILED ($((SECONDS - t))s)"; echo "$name FAILED $((SECONDS - t))s" >> "$SUMMARY"; return 1
  fi
}

xcode() {
  sudo xcode-select -s "$(ls -d /Applications/Xcode_26*.app | sort -V | tail -1)"
  xcodebuild -version
  xcrun simctl list runtimes
}

install_deps() {
  cd "$W/src" && npm ci --no-audit --no-fund
}

patch_config() {
  cd "$W/src/apps/mobile" && node -e '
    const fs = require("fs");
    const j = JSON.parse(fs.readFileSync("app.json", "utf8"));
    j.expo.ios.supportsTablet = process.env.IN_TABLET === "true";
    j.expo.updates = { ...j.expo.updates, enabled: false };
    fs.writeFileSync("app.json", JSON.stringify(j, null, 2));
    console.log("supportsTablet", j.expo.ios.supportsTablet, "updates.enabled", j.expo.updates.enabled);
  '
}

# the e2e build's environment (eas.json profile e2e): stub examiner and audio, no accounts, dev-seed on
export MAESTRO_DRIVER_STARTUP_TIMEOUT=600000   # the runner's simulators are slow to start the iOS driver (2026-12-12)
export EXPO_PUBLIC_EXAMINER_URL="stub:" EXPO_PUBLIC_AUDIO_URL="stub:audio" EXPO_PUBLIC_SUPABASE_ANON_KEY="" \
  EXPO_PUBLIC_EXAMINER_KEY="" CI=1 EXPO_NO_TELEMETRY=1
# IN_AUDIO=real: the app's own audio host instead of the stub (read-only downloads), for shots of the player
if [ "${IN_AUDIO:-stub}" = real ]; then unset EXPO_PUBLIC_AUDIO_URL; fi

prebuild() {
  cd "$W/src/apps/mobile" && npx expo prebuild --platform ios --clean
}

build() {
  cd "$W/src/apps/mobile/ios" || return 1
  local ws; ws="$(ls -d *.xcworkspace | head -1)"
  xcodebuild -workspace "$ws" -scheme "${ws%.xcworkspace}" -configuration Release -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$RUNNER_TEMP/dd" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build
  local app; app="$(ls -d "$RUNNER_TEMP"/dd/Build/Products/Release-iphonesimulator/*.app | head -1)"
  echo "$app" > "$RUNNER_TEMP/app-path"
  plutil -p "$app/Info.plist" | grep -E 'UIDeviceFamily|UIRequiresFullScreen|UISupportedInterfaceOrientations|CFBundleShortVersionString|CFBundleVersion' -A5
}

maestro_install() {
  curl -fsSL "https://get.maestro.mobile.dev" | bash
  "$HOME/.maestro/bin/maestro" --version
}

device() { # device <name prefix>
  local prefix="$1" slug; slug="$(echo "$prefix" | tr -cs 'A-Za-z0-9' '-' | sed 's/-$//')"
  local dir="$OUT/devices/$slug"; mkdir -p "$dir/shots"
  local type runtime udid app
  # the newest iOS runtime, and of the device types it supports whose name starts with the prefix the newest model (the
  # highest minimum runtime; the list also holds old models, e.g. iPad mini 5th generation, whose screen differs)
  xcrun simctl list devicetypes -j > "$RUNNER_TEMP/types.json"
  read -r runtime type < <(xcrun simctl list runtimes -j | python3 -c "
import json, sys
p = sys.argv[1]
v = lambda s: [int(x) for x in s.split('.')]
mins = {t['identifier']: t.get('minRuntimeVersionName') or str(t.get('minRuntimeVersion', '0')) for t in json.load(open(sys.argv[2]))['devicetypes']}
rs = [r for r in json.load(sys.stdin)['runtimes'] if r['platform'] == 'iOS' and r['isAvailable']]
r = sorted(rs, key=lambda r: v(r['version']))[-1]
ts = [t['identifier'] for t in r.get('supportedDeviceTypes', []) if t['name'].startswith(p)]
ts.sort(key=lambda i: v(mins.get(i, '0')) if mins.get(i, '0').replace('.', '').isdigit() else [0])
print(r['identifier'], ts[-1] if ts else '')" "$prefix" "$RUNNER_TEMP/types.json")
  [ -n "$type" ] || { echo "no device type starting with $prefix"; return 1; }
  echo "type $type runtime $runtime" | tee "$dir/device.txt"
  udid="$(xcrun simctl create "t-$slug" "$type" "$runtime")"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b
  # a clean status bar, as in store screenshots: Apple's 9:41 on Tue Jan 9 (an ISO date sets the iPad's date too, else it shows today)
  # (the ISO form fastlane snapshot uses; a run with "...Z" got no override at all, so plain 9:41 is the fallback, and the result is logged)
  local bar=(--dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100)
  xcrun simctl status_bar "$udid" override --time "2007-01-09T09:41:00+00:00" "${bar[@]}" 2>&1 || true
  if ! xcrun simctl status_bar "$udid" list 2>&1 | tee "$dir/status-bar.txt" | grep -q '9:41'; then
    echo "status bar: the ISO date did not take, plain 9:41"
    xcrun simctl status_bar "$udid" override --time "9:41" "${bar[@]}" 2>&1 || true
    xcrun simctl status_bar "$udid" list 2>&1 | tee -a "$dir/status-bar.txt" || true
  fi
  app="$(cat "$RUNNER_TEMP/app-path")"
  xcrun simctl install "$udid" "$app"
  local rec=
  if [ "${IN_VIDEO:-false}" = true ]; then xcrun simctl io "$udid" recordVideo --codec h264 --force "$dir/video.mp4" & rec=$!; fi
  sleep 2
  # a plain shot of the first screen, whatever Maestro can see (an iPhone-only app on an iPad runs in a window Maestro can't read)
  xcrun simctl launch "$udid" cz.maturiteka.app || true
  sleep 25
  xcrun simctl io "$udid" screenshot "$dir/shots/00-launch.png" || true
  xcrun simctl terminate "$udid" cz.maturiteka.app || true
  local ok=0 f
  IFS=',' read -ra FLOWS <<< "$IN_FLOWS"
  for f in "${FLOWS[@]}"; do
    f="$(echo "$f" | xargs)"
    ( cd "$dir/shots" && "$HOME/.maestro/bin/maestro" --device "$udid" test --test-output-dir "$dir/maestro" \
        "$W/src/apps/mobile/$f" ) || ok=1
  done
  xcrun simctl io "$udid" screenshot "$dir/shots/zz-last.png" || true
  if [ -n "$rec" ]; then kill -INT "$rec"; wait "$rec" || true; fi
  find "$dir/maestro" -name '*.png' -exec cp {} "$dir/shots/" \; 2>/dev/null || true
  xcrun simctl shutdown "$udid" || true
  xcrun simctl delete "$udid" || true
  return $ok
}

stage xcode xcode || exit 1
stage npm-ci install_deps || exit 1
stage patch-config patch_config || exit 1
stage prebuild prebuild || exit 1
stage build build || exit 1
stage maestro-install maestro_install || exit 1
status=0
IFS=',' read -ra DEVICES <<< "$IN_DEVICES"
for d in "${DEVICES[@]}"; do
  d="$(echo "$d" | xargs)"
  stage "device-$(echo "$d" | tr -cs 'A-Za-z0-9' '-' | sed 's/-$//')" device "$d" || status=1
done
exit $status
