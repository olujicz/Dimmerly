#!/usr/bin/env bash
# Inspects a finished Dimmerly DMG the way a user's Mac will see it.
#
# Usage: packaging/dmg/verify-dmg.sh <dmg> <version> <build number> <minimum macOS> <team ID>
#
# Run after signing, notarization, and stapling. The checks are read-only.
set -euo pipefail

if [[ $# -ne 5 ]]; then
    echo "Usage: $0 <dmg> <version> <build number> <minimum macOS> <team ID>" >&2
    exit 64
fi

dmg_path="$1"
expected_version="$2"
expected_build="$3"
expected_minimum_macos="$4"
expected_team_id="$5"
expected_format="ULMO"
app_name="Dimmerly.app"

failures=0
fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}
pass() {
    echo "ok: $*"
}

expected_app_group="${expected_team_id}.rs.in.olujic.dimmerly"
scratch_dir="$(mktemp -d "${TMPDIR:-/tmp}/dimmerly-dmg-entitlements.XXXXXX")"
trap 'rm -rf "$scratch_dir"' EXIT

# Prints an entitlement value from the final signature, or nothing if it is absent.
entitlement_value() {
    local entitlements="$1"
    local key="$2"
    /usr/libexec/PlistBuddy -c "Print :$key" "$entitlements" 2>/dev/null || true
}

# Checks the final entitlements of one signed bundle.
# Usage: check_entitlements <bundle> <label> <requires sandbox: yes|no>
check_entitlements() {
    local bundle="$1"
    local label="$2"
    local requires_sandbox="$3"
    local entitlements
    entitlements="$scratch_dir/$(basename "$bundle").entitlements.plist"

    if ! codesign -d --entitlements - --xml "$bundle" > "$entitlements" 2>/dev/null ||
       ! plutil -lint -s "$entitlements" >/dev/null 2>&1; then
        fail "$label entitlements could not be read"
        return
    fi

    if [[ -z "$(entitlement_value "$entitlements" com.apple.security.get-task-allow)" ]]; then
        pass "$label has no get-task-allow entitlement"
    else
        fail "$label has the com.apple.security.get-task-allow entitlement"
    fi

    if entitlement_value "$entitlements" com.apple.security.application-groups \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        | grep -Fxq "$expected_app_group"; then
        pass "$label has the $expected_app_group app group"
    else
        fail "$label is missing the $expected_app_group app group"
    fi

    if [[ "$requires_sandbox" == "yes" ]]; then
        if [[ "$(entitlement_value "$entitlements" com.apple.security.app-sandbox)" == "true" ]]; then
            pass "$label is sandboxed"
        else
            fail "$label is not sandboxed"
        fi
    fi
}

# Checks team, Hardened Runtime, and secure timestamp of one signed bundle.
# Usage: check_signature <bundle> <label>
check_signature() {
    local bundle="$1"
    local label="$2"
    local signature
    signature="$(codesign -dvvv "$bundle" 2>&1 || true)"

    if grep -q "^TeamIdentifier=${expected_team_id}$" <<<"$signature"; then
        pass "$label is signed by team $expected_team_id"
    else
        fail "$label is not signed by team $expected_team_id"
    fi
    if grep -Eq "^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime" <<<"$signature"; then
        pass "$label has the Hardened Runtime enabled"
    else
        fail "$label does not have the Hardened Runtime enabled"
    fi
    if grep -q "^Timestamp=" <<<"$signature"; then
        pass "$label signature has a secure timestamp"
    else
        fail "$label signature has no secure timestamp"
    fi
}

if [[ ! -f "$dmg_path" ]]; then
    echo "DMG not found: $dmg_path" >&2
    exit 1
fi

format="$(hdiutil imageinfo -plist "$dmg_path" 2>/dev/null | plutil -extract Format raw -o - -)"
if [[ "$format" == "$expected_format" ]]; then
    pass "image format is $format"
else
    fail "image format is $format, expected $expected_format"
fi

dmg_signature="$(codesign -dvvv "$dmg_path" 2>&1 || true)"
if grep -q "^TeamIdentifier=${expected_team_id}$" <<<"$dmg_signature"; then
    pass "DMG is signed by team $expected_team_id"
else
    fail "DMG is not signed by team $expected_team_id"
fi
if grep -q "^Timestamp=" <<<"$dmg_signature"; then
    pass "DMG signature has a secure timestamp"
else
    fail "DMG signature has no secure timestamp"
fi

mount_point="$(mktemp -d "${TMPDIR:-/tmp}/dimmerly-dmg-verify.XXXXXX")"
detach() {
    hdiutil detach "$mount_point" -quiet 2>/dev/null || hdiutil detach "$mount_point" -force -quiet 2>/dev/null || true
    rmdir "$mount_point" 2>/dev/null || true
    rm -rf "$scratch_dir"
}
trap detach EXIT

if ! hdiutil attach "$dmg_path" -readonly -nobrowse -noautoopen -mountpoint "$mount_point" -quiet; then
    echo "FAIL: could not mount $dmg_path" >&2
    exit 1
fi

app_path="$mount_point/$app_name"
if [[ -d "$app_path" ]]; then
    pass "$app_name is present"
else
    fail "$app_name is missing"
fi

if [[ -L "$mount_point/Applications" && "$(readlink "$mount_point/Applications")" == "/Applications" ]]; then
    pass "Applications shortcut points to /Applications"
else
    fail "Applications shortcut is missing or does not point to /Applications"
fi

for layout_file in .DS_Store .background.tiff .VolumeIcon.icns; do
    if [[ -f "$mount_point/$layout_file" ]]; then
        pass "$layout_file is present"
    else
        fail "$layout_file is missing"
    fi
done

unexpected="$(find "$mount_point" -mindepth 1 -maxdepth 1 \
    ! -name "$app_name" ! -name Applications \
    ! -name .DS_Store ! -name .background.tiff ! -name .VolumeIcon.icns \
    ! -name .fseventsd ! -name .Trashes \
    -exec basename {} \;)"
if [[ -z "$unexpected" ]]; then
    pass "no unexpected items at the volume root"
else
    fail "unexpected items at the volume root: $(tr '\n' ' ' <<<"$unexpected")"
fi

if [[ -d "$app_path" ]]; then
    info_plist="$app_path/Contents/Info.plist"
    plist_value() {
        /usr/libexec/PlistBuddy -c "Print :$1" "$info_plist" 2>/dev/null || true
    }

    app_version="$(plist_value CFBundleShortVersionString)"
    if [[ "$app_version" == "$expected_version" ]]; then
        pass "app version is $app_version"
    else
        fail "app version is $app_version, expected $expected_version"
    fi

    app_build="$(plist_value CFBundleVersion)"
    if [[ "$app_build" == "$expected_build" ]]; then
        pass "app build is $app_build"
    else
        fail "app build is $app_build, expected $expected_build"
    fi

    minimum_macos="$(plist_value LSMinimumSystemVersion)"
    if [[ "$minimum_macos" == "$expected_minimum_macos" ]]; then
        pass "minimum macOS is $minimum_macos"
    else
        fail "minimum macOS is $minimum_macos, expected $expected_minimum_macos"
    fi

    if toolchain="$(bash "$(dirname "${BASH_SOURCE[0]}")/../../.github/scripts/verify-built-xcode.sh" "$app_path" 2>&1)"; then
        pass "$toolchain"
    else
        fail "$toolchain"
    fi

    executable="$app_path/Contents/MacOS/$(plist_value CFBundleExecutable)"
    architectures="$(lipo -archs "$executable" 2>/dev/null || true)"
    if [[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]]; then
        pass "app is universal ($architectures)"
    else
        fail "app architectures are '$architectures', expected arm64 and x86_64"
    fi

    if codesign --verify --deep --strict "$app_path" 2>/dev/null; then
        pass "app signature verifies"
    else
        fail "app signature does not verify"
    fi

    check_signature "$app_path" "app"
    check_entitlements "$app_path" "app" no

    extensions=()
    while IFS= read -r -d '' extension; do
        extensions+=("$extension")
    done < <(find "$app_path/Contents/PlugIns" -mindepth 1 -maxdepth 1 -name '*.appex' -print0 2>/dev/null)
    if (( ${#extensions[@]} > 0 )); then
        pass "app contains ${#extensions[@]} app extension(s)"
    else
        fail "app contains no app extensions in Contents/PlugIns"
    fi
    for extension in ${extensions[@]+"${extensions[@]}"}; do
        extension_label="$(basename "$extension")"
        check_signature "$extension" "$extension_label"
        check_entitlements "$extension" "$extension_label" yes
    done

    # The HiDPI helper: a one-shot tool the direct download's HiDPI settings run as root. It is
    # signed like the app and covers the same architectures, since it runs on its own.
    helper="$app_path/Contents/MacOS/DimmerlyHiDPIHelper"
    if [[ -x "$helper" ]]; then
        pass "app contains the HiDPI helper"
        check_signature "$helper" "HiDPI helper"
        # The same identity the app demands before it asks for a password: the helper's own
        # identifier, the release team, and a Developer ID Application certificate.
        helper_requirement="=identifier \"DimmerlyHiDPIHelper\" and anchor apple generic and certificate leaf[subject.OU] = \"${expected_team_id}\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        if codesign --verify --strict -R "$helper_requirement" "$helper" 2>/dev/null; then
            pass "HiDPI helper satisfies the identifier, team and Developer ID requirement"
        else
            fail "HiDPI helper does not satisfy the identifier, team and Developer ID requirement"
        fi
        helper_architectures="$(lipo -archs "$helper" 2>/dev/null || true)"
        if [[ " $helper_architectures " == *" arm64 "* && " $helper_architectures " == *" x86_64 "* ]]; then
            pass "HiDPI helper is universal ($helper_architectures)"
        else
            fail "HiDPI helper architectures are '$helper_architectures', expected arm64 and x86_64"
        fi
    else
        fail "app does not contain Contents/MacOS/DimmerlyHiDPIHelper"
    fi

    # The monitor standby helper: relaunches Dimmerly after a crash while a monitor is in standby, so
    # the monitor wakes. It runs on its own, so it is signed like the app and covers the same
    # architectures. It is a plain file the app starts, not a link to somewhere else.
    standby_helper="$app_path/Contents/MacOS/DimmerlyStandbyHelper"
    if [[ -L "$standby_helper" ]]; then
        fail "monitor standby helper is a symbolic link"
    elif [[ -f "$standby_helper" && -x "$standby_helper" ]]; then
        pass "app contains the monitor standby helper"
        check_signature "$standby_helper" "monitor standby helper"
        standby_requirement="=identifier \"DimmerlyStandbyHelper\" and anchor apple generic and certificate leaf[subject.OU] = \"${expected_team_id}\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        if codesign --verify --strict -R "$standby_requirement" "$standby_helper" 2>/dev/null; then
            pass "monitor standby helper satisfies the identifier, team and Developer ID requirement"
        else
            fail "monitor standby helper does not satisfy the identifier, team and Developer ID requirement"
        fi
        standby_architectures="$(lipo -archs "$standby_helper" 2>/dev/null || true)"
        if [[ " $standby_architectures " == *" arm64 "* && " $standby_architectures " == *" x86_64 "* ]]; then
            pass "monitor standby helper is universal ($standby_architectures)"
        else
            fail "monitor standby helper architectures are '$standby_architectures', expected arm64 and x86_64"
        fi
    else
        fail "app does not contain Contents/MacOS/DimmerlyStandbyHelper"
    fi

    # Sparkle, the direct download's updater: present, signed like the app, and configured
    # from packaging/sparkle/SparkleInfo.plist.
    sparkle_dir="$app_path/Contents/Frameworks/Sparkle.framework"
    if [[ -d "$sparkle_dir" ]]; then
        pass "app contains Sparkle.framework"
        check_signature "$sparkle_dir" "Sparkle.framework"
        check_signature "$sparkle_dir/Versions/B/Autoupdate" "Sparkle Autoupdate"
        check_signature "$sparkle_dir/Versions/B/Updater.app" "Sparkle Updater.app"
        while IFS= read -r -d '' xpc_service; do
            check_signature "$xpc_service" "Sparkle $(basename "$xpc_service")"
        done < <(find "$sparkle_dir/Versions/B/XPCServices" -mindepth 1 -maxdepth 1 -name '*.xpc' -print0 2>/dev/null)
    else
        fail "app does not contain Contents/Frameworks/Sparkle.framework"
    fi

    # The app's SU* keys must be exactly the ones in packaging/sparkle/SparkleInfo.plist, with
    # the same values. Any other Sparkle setting (automatic checks, automatic install, system
    # profiling, ...) is off on purpose or left to the user, so an extra key fails too.
    sparkle_settings="$(dirname "${BASH_SOURCE[0]}")/../sparkle/SparkleInfo.plist"
    while IFS=$'\t' read -r verdict message; do
        if [[ "$verdict" == ok ]]; then pass "$message"; else fail "$message"; fi
    done < <(/usr/bin/python3 -I -c 'import plistlib, sys
with open(sys.argv[1], "rb") as f:
    expected = plistlib.load(f)
with open(sys.argv[2], "rb") as f:
    actual = {key: value for key, value in plistlib.load(f).items() if key.startswith("SU")}
for key in sorted(expected.keys() | actual.keys()):
    if key not in actual:
        print(f"fail\tInfo.plist is missing {key}")
    elif key not in expected:
        print(f"fail\tInfo.plist sets {key}, which SparkleInfo.plist does not")
    elif actual[key] != expected[key]:
        print(f"fail\tInfo.plist {key} is {actual[key]!r}, expected {expected[key]!r}")
    else:
        print(f"ok\tInfo.plist {key} matches packaging/sparkle/SparkleInfo.plist")' "$sparkle_settings" "$info_plist")

    if xcrun stapler validate -q "$app_path" 2>/dev/null; then
        pass "app has a stapled notarization ticket"
    else
        fail "app has no stapled notarization ticket"
    fi
fi

if [[ "$failures" -gt 0 ]]; then
    echo "$failures DMG check(s) failed." >&2
    exit 1
fi

echo "All DMG checks passed."
