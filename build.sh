#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")" && pwd)"
cd "$project_dir"
destination=/Applications/BLEUnlock.app
artifact_dir="$project_dir/.artifacts"
mkdir -p "$artifact_dir"
build_dir="$(mktemp -d "$artifact_dir/local-build.XXXXXX")"
install_dir=
cleanup() {
    if [[ -n "$install_dir" ]]; then
        if [[ ! -e "$destination" && -d "$install_dir/previous.app" ]]; then
            mv "$install_dir/previous.app" "$destination" || return
        fi
        rm -rf "$install_dir"
    fi
    rm -rf "$build_dir"
    rmdir "$artifact_dir" 2>/dev/null || true
}
trap cleanup EXIT

if command -v go >/dev/null; then
    go clean -cache
fi

project_version="$(awk '/CURRENT_PROJECT_VERSION = / { sub(/;/, "", $3); print $3; exit }' BLEUnlock.xcodeproj/project.pbxproj)"
installed_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$destination/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$installed_version" =~ ^[0-9]+$ ]] && ((installed_version > project_version)); then
    project_version="$installed_version"
fi
build_version=$((project_version + 1))

sign_identity="${BLEUNLOCK_SIGN_IDENTITY:-}"
sign_team="${BLEUNLOCK_SIGN_TEAM:-}"
if [[ -z "$sign_identity" ]]; then
    sign_teams="$(security find-identity -v -p codesigning | awk -v team="$sign_team" '
        /"Developer ID Application: / {
            sub(/^.*\(/, "")
            sub(/\)".*$/, "")
            if (team == "" || $0 == team) print
        }
    ' | sort -u)"
    if [[ -z "$sign_teams" || "$sign_teams" == *$'\n'* ]]; then
        echo "Select a Developer ID with BLEUNLOCK_SIGN_TEAM or set BLEUNLOCK_SIGN_IDENTITY explicitly." >&2
        exit 1
    fi
    sign_identity="Developer ID Application"
    sign_team="$sign_teams"
fi
signing_settings=("CODE_SIGN_IDENTITY=$sign_identity")
if [[ -n "$sign_team" ]]; then
    signing_settings+=("DEVELOPMENT_TEAM=$sign_team")
fi
deployment_settings=()
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if (( ${sdk_version%%.*} >= 27 )); then
    deployment_settings=(MACOSX_DEPLOYMENT_TARGET=12.0)
fi
xcodebuild -project BLEUnlock.xcodeproj -scheme BLEUnlock -configuration Release \
    -derivedDataPath "$build_dir" CURRENT_PROJECT_VERSION="$build_version" \
    SYMROOT="$build_dir/Build/Products" OBJROOT="$build_dir/Build/Intermediates.noindex" \
    SHARED_PRECOMPS_DIR="$build_dir/Build/Intermediates.noindex/PrecompiledHeaders" \
    "${signing_settings[@]}" ${deployment_settings[@]+"${deployment_settings[@]}"} build

built_app="$build_dir/Build/Products/Release/BLEUnlock.app"
actual_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$built_app/Contents/Info.plist")"
[[ "$actual_version" == "$build_version" ]]
codesign --verify --deep --strict "$built_app"
signed_team="$(codesign --display --verbose=2 "$built_app" 2>&1 | awk -F= '/^TeamIdentifier=/ { print $2 }')"
if [[ "$sign_identity" != "-" && ( ! "$signed_team" =~ ^[A-Z0-9]{10}$ || ( -n "$sign_team" && "$signed_team" != "$sign_team" ) ) ]]; then
    echo "The built app has no stable signing team." >&2
    exit 1
fi

install_dir="$(mktemp -d "$(dirname "$destination")/.bleunlock-install.XXXXXX")"
ditto "$built_app" "$install_dir/BLEUnlock.app"
codesign --verify --deep --strict "$install_dir/BLEUnlock.app"

running_pids="$(pgrep -f "^$destination/Contents/MacOS/BLEUnlock$" || true)"
if [[ -n "$running_pids" ]]; then
    while IFS= read -r pid; do
        kill -TERM "$pid" 2>/dev/null || true
        for attempt in {1..30}; do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            sleep 0.2
        done
        if kill -0 "$pid" 2>/dev/null; then
            echo "BLEUnlock is still running (PID $pid)." >&2
            exit 1
        fi
    done <<< "$running_pids"
fi

if [[ -e "$destination" ]]; then
    mv "$destination" "$install_dir/previous.app"
fi
mv "$install_dir/BLEUnlock.app" "$destination"
if [[ -n "$running_pids" ]]; then
    open -g -a "$destination"
fi
echo "Installed $destination (build $build_version)"
