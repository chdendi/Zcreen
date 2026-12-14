#!/bin/bash
set -euo pipefail

archive="${1:?Expected a release ZIP}"
version="${2:?Expected a release version}"
app_name="${3:-Zcreen}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Older updaters use unzip, which leaves AppleDouble files inside a signed bundle
# unless ditto stored them separately under __MACOSX. Check the actual release ZIP.
for extractor in unzip ditto; do
    echo "==> Checking ${archive} with ${extractor}..."
    destination="${work}/${extractor}"
    if [[ "${extractor}" == unzip ]]; then
        /usr/bin/unzip -oq "${archive}" -d "${destination}"
    else
        /usr/bin/ditto -x -k "${archive}" "${destination}"
    fi

    app="${destination}/${app_name}.app"
    binary="${app}/Contents/MacOS/${app_name}"
    plist="${app}/Contents/Info.plist"
    [[ -d "${app}" && ! -L "${app}" && -x "${binary}" ]]
    codesign --verify --deep --strict --all-architectures "${app}"
    test "$(plutil -extract CFBundleIdentifier raw "${plist}")" = "com.zcreen.app"
    test "$(plutil -extract CFBundleShortVersionString raw "${plist}")" = "${version}"
    test "$(plutil -extract CFBundleVersion raw "${plist}")" = "${version}"
    test "$(plutil -extract LSMinimumSystemVersion raw "${plist}")" = "13.0"
    for arch in arm64 x86_64; do
        xcrun lipo "${binary}" -verify_arch "${arch}"
        xcrun vtool -arch "${arch}" -show-build "${binary}" | grep -Eq 'minos +13\.0$'
    done
done
