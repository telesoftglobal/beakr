#!/bin/sh
set -eu

package_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$package_dir"

# Pass the same SwiftPM options to each invocation, e.g. a scratch path.
swift build "$@" --product BeakrNetIdentityFixture
products_dir=$(swift build "$@" --show-bin-path)
helper_path="$products_dir/BeakrNetIdentityFixture"
test -x "$helper_path"
BEAKR_IDENTITY_FIXTURE_HELPER="$helper_path" swift test "$@" --filter fileBackedIdentitySubprocesses
