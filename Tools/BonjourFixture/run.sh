#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/beakr-bonjour-fixture.XXXXXXXX")"
mkdir -p "$scratch/Apps/BeakrTests" "$scratch/Packages"
ditto "$root/Apps/Beakr.xcodeproj" "$scratch/Apps/Beakr.xcodeproj"
ln -s "$root/Apps/Beakr" "$scratch/Apps/Beakr"
ln -s "$root/Apps/BeakrUITests" "$scratch/Apps/BeakrUITests"
ln -s "$root/Apps/KeychainScopeHost" "$scratch/Apps/KeychainScopeHost"
ln -s "$root/Packages/BeakrNet" "$scratch/Packages/BeakrNet"
cp "$root/Apps/BeakrTests/SelectedProfileBonjourFixtureTests.swift" "$scratch/Apps/BeakrTests/SelectedProfileBonjourFixtureTests.swift"

/usr/bin/python3 - "$root" "$scratch" <<'PY'
import pathlib, plistlib, sys
root, scratch = map(pathlib.Path, sys.argv[1:])
with (root / 'Apps/Beakr/Info.plist').open('rb') as source:
    info = plistlib.load(source)
info.setdefault('NSBonjourServices', []).append('_beakrtest._tcp')
with (scratch / 'Info.plist').open('wb') as output:
    plistlib.dump(info, output)
entitlements = {'com.apple.security.app-sandbox': True,
                'com.apple.security.network.client': True,
                'com.apple.security.network.server': True}
with (scratch / 'Fixture.entitlements').open('wb') as output:
    plistlib.dump(entitlements, output)
(scratch / 'Fixture.xcconfig').write_text(f'''INFOPLIST_FILE = {scratch}/Info.plist
PRODUCT_BUNDLE_IDENTIFIER = net.beakr.fixture.$(PRODUCT_NAME:rfc1034identifier)
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = -
DEVELOPMENT_TEAM =
PROVISIONING_PROFILE_SPECIFIER =
CODE_SIGN_ENTITLEMENTS = {scratch}/Fixture.entitlements
''')
PY

echo "Fixture files and test results: $scratch"
xcodebuild test -project "$scratch/Apps/Beakr.xcodeproj" -scheme Beakr \
    -destination 'platform=macOS' -xcconfig "$scratch/Fixture.xcconfig" \
    -derivedDataPath "$scratch/DerivedData" -resultBundlePath "$scratch/Fixture.xcresult" -parallel-testing-enabled NO \
    '-only-testing:BeakrTests/SelectedProfileBonjourFixtureTests/hostedTestStartupIsIsolated()' \
    '-only-testing:BeakrTests/SelectedProfileBonjourFixtureTests/selectedProfileChannelsOverBonjour()'

xcrun xcresulttool get test-results summary --path "$scratch/Fixture.xcresult" --format json > "$scratch/summary.json"
/usr/bin/python3 - "$scratch/summary.json" <<'PY'
import json, sys
with open(sys.argv[1]) as source:
    result = json.load(source)
if result.get('passedTests') != 2 or result.get('totalTestCount') != 2 or result.get('skippedTests') != 0:
    raise SystemExit('Expected both isolated tests to pass; inspect the test result bundle.')
print('Both isolated fixture tests passed.')
PY
