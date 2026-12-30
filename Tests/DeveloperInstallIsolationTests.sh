#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Vorssaint

set -euo pipefail
cd "$(dirname "$0")/.."
install_test_dir=$(mktemp -d)
trap 'command rm -rf "$install_test_dir"' EXIT

# Run the real installation block against disposable bundles. No process is
# stopped and no app under /Applications is read, removed or installed.
sed -n '/^if (( INSTALL )); then$/,$p' build.sh \
    | sed 's|/Applications|$install_test_dir/Applications|g' > "$install_test_dir/install.zsh"
[[ -s "$install_test_dir/install.zsh" ]]
mkdir -p "$install_test_dir/Applications" "$install_test_dir/stage"
print new > "$install_test_dir/stage/content"
INSTALL=1
INTEGRATED=0
STAGE="$install_test_dir/stage"
stopped=()
signed=()
stop_process() { stopped+=("$1"); }
sign_installed_bundle() { signed+=("$1"); }

for DEV in 1 0; do
    stopped=()
    signed=()
    for name in Vorss 'Vorssaint Utils' Vorssaint 'Vorssaint (Developer)'; do
        mkdir -p "$install_test_dir/Applications/$name.app"
        print original > "$install_test_dir/Applications/$name.app/content"
    done
    if (( DEV )); then
        APP_NAME='Vorssaint (Developer)'
        EXECUTABLE=VorssaintDeveloper
    else
        APP_NAME=Vorssaint
        EXECUTABLE=Vorssaint
    fi
    source "$install_test_dir/install.zsh"
    [[ "$(cat "$install_test_dir/Applications/$APP_NAME.app/content")" == new ]]
    [[ "${signed[*]}" == "$install_test_dir/Applications/$APP_NAME.app" ]]
    if (( DEV )); then
        [[ "${stopped[*]}" == VorssaintDeveloper ]]
        for name in Vorss 'Vorssaint Utils' Vorssaint; do
            [[ "$(cat "$install_test_dir/Applications/$name.app/content")" == original ]]
        done
    else
        [[ "${stopped[*]}" == 'Vorssaint Vorss VorssaintUtils' ]]
        [[ ! -e "$install_test_dir/Applications/Vorss.app" ]]
        [[ ! -e "$install_test_dir/Applications/Vorssaint Utils.app" ]]
        [[ "$(cat "$install_test_dir/Applications/Vorssaint (Developer).app/content")" == original ]]
    fi
done

sed -n '/^integrated_signing_requirement() {$/,/^}$/p; /^verify_integrated_install_identity() {$/,/^}$/p' build.sh > "$install_test_dir/identity.zsh"
source "$install_test_dir/identity.zsh"
make_test_bundle() {
    local app="$1" requirement="$2"
    mkdir -p "$app/Contents/MacOS"
    cp /bin/echo "$app/Contents/MacOS/IdentityFixture"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.notchdesk.test</string>
<key>CFBundleExecutable</key><string>IdentityFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    if [[ -n "$requirement" ]]; then
        /usr/bin/codesign --force --sign - -r="designated => $requirement" "$app" >/dev/null 2>&1
    else
        /usr/bin/codesign --force --sign - "$app" >/dev/null 2>&1
    fi
}
installed_app="$install_test_dir/Installed.app"
same_identity="$install_test_dir/Same Identity.app"
other_identity="$install_test_dir/Other Identity.app"
ad_hoc_app="$install_test_dir/Ad Hoc.app"
make_test_bundle "$installed_app" 'identifier "local.notchdesk.test"'
make_test_bundle "$same_identity" 'identifier "local.notchdesk.test"'
make_test_bundle "$other_identity" 'identifier "local.notchdesk.other"'
make_test_bundle "$ad_hoc_app" ''
[[ -z "$(integrated_signing_requirement "$installed_app")" ]]
# Simulate the persistent signing requirements independently of the identities
# installed on this test machine. codesign still verifies the replacement.
integrated_signing_requirement() {
    case "$1" in
        "$installed_app"|"$same_identity") print -r -- 'identifier "local.notchdesk.test"' ;;
        "$other_identity") print -r -- 'identifier "local.notchdesk.other"' ;;
    esac
}
apple_development_authority() {
    if [[ "$1" == "$other_identity" ]]; then print -r -- 'Apple Development: Test'; fi
}
verify_integrated_install_identity "$installed_app" "$same_identity"
verify_integrated_install_identity "$ad_hoc_app" "$same_identity"
if verify_integrated_install_identity "$installed_app" "$other_identity" 2>/dev/null; then
    print -u2 'An install with a different signing identity should be rejected'
    exit 1
fi
verify_integrated_install_identity "$installed_app" "$other_identity" 1
if verify_integrated_install_identity "$installed_app" "$ad_hoc_app" 2>/dev/null; then
    print -u2 'An ad-hoc install should be rejected'
    exit 1
fi
print 'DEVELOPER INSTALL ISOLATION TESTS OK'
