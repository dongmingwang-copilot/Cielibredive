#!/bin/bash
# Build, sign and open Cielibredive.
set -euo pipefail
cd "$(dirname "$0")"
case "$*" in
  --screen-test)
    swift build --package-path app --product Cielibredive >&2
    exec "$(swift build --package-path app --show-bin-path)/Cielibredive" --screen-test ;;
  --test-contracts)
    # No app launch, real input, recording, signing, Python child or network.
    exec swift test --package-path app --filter 'AgentTests|PolicyTests|VerificationTests' ;;
  ""|--self-test|--build) ;;
  *) echo 'Usage: ./start_app.sh [--self-test|--build|--test-contracts|--screen-test]' >&2; exit 2;;
esac
[[ -x .venv/bin/python ]] || { echo "Local .venv missing" >&2; exit 2; }
app="$PWD/app/build/Cielibredive.app"
binary="$app/Contents/MacOS/Cielibredive"
plist=app/Resources/Cielibredive-Info.plist
login="$HOME/Library/Keychains/login.keychain-db"
cert=.phase0/Cielibredive-Development.cer

# macOS ties the screen and accessibility permissions to this certificate, so an ad-hoc signature is not a fallback.
[[ -f "$cert" ]] || { echo "Signing certificate missing: $cert" >&2; exit 3; }
identity="$(/usr/bin/openssl x509 -inform DER -in "$cert" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)"

if [[ ! -x "$binary" || "$*" == --build ]] ||
   [[ -n "$(find app/Sources/Cielibredive app/Package.swift app/Resources -newer "$binary" -print -quit)" ]]; then
  swift build --package-path app -c release --product Cielibredive >&2
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$plist" "$app/Contents/Info.plist"
  cp app/Resources/AppIcon.icns "$app/Contents/Resources/"
  cp "$(swift build --package-path app -c release --show-bin-path)/Cielibredive" "$binary"
  /usr/bin/codesign --force --timestamp=none --keychain "$login" --sign "$identity" "$app"
fi
/usr/bin/codesign --verify --strict -R="identifier \"local.cielibre.Cielibredive\" and certificate leaf = H\"$identity\"" "$app"
case "$*" in
  --build) ;;
  --self-test)
    # Through `open`, so macOS checks this app's own permissions and not those of the calling terminal.
    log="$(mktemp -t cielibredive)"
    trap 'rm -f "$log"' EXIT
    open -n -W --stdout "$log" "$app" --args --self-test
    cat "$log"
    tail -1 "$log" | grep -qx "self-test passed" ;;
  *) open "$app" ;;
esac
