#!/bin/bash
set -euo pipefail
export LC_ALL=C COPYFILE_DISABLE=1
cd "$(dirname "$0")/.."
project=$PWD
version=1.0.1
target="$project/dist/HP-LaserJet-M1132-USB-arm64-$version.pkg"
work=$(mktemp -d "${TMPDIR:-/tmp}/laserjet-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
base="$work/payload"
app='Сканер HP M1132.app'
make -C print all
scan/build.sh "$work/m1132-escl"
integration/build.sh "$work/integration"
mkdir -p "$base" "$project/dist"
install -m 755 print/build/rastertozjs "$work/m1132-escl" 'Удалить M1132.command' "$base/"
install -m 644 print/build/HP_LaserJet_M1132_USB.ppd "$base/M1132.ppd"
install -m 644 packaging/local.laserjet.m1132.scan.plist "$base/"
cp -RX "$work/integration/$app" "$base/$app"

# Ship complete corresponding source with the local installer, without build
# caches, documents captured during testing, or downloaded prebuilt drivers.
/usr/bin/tar -czf "$base/sources.tar.gz" --format ustar --uid 0 --gid 0 --uname root --gname wheel \
    --no-mac-metadata --no-xattrs --no-acls --no-fflags \
    --exclude build --exclude build.noindex --exclude bin --exclude module-cache --exclude __pycache__ \
    --exclude .DS_Store --exclude '._*' --exclude '*.pyc' --exclude '*.log' \
    --exclude '*.png' --exclude '*.jpg' --exclude '*.jpeg' --exclude '*.pdf' \
    LICENSE NOTICE.md print scan integration packaging 'Удалить M1132.command'
printf '%s\n' local.laserjet.m1132.usb > "$base/package-id"
install -m 644 LICENSE "$base/COPYING"
install -m 644 NOTICE.md "$base/NOTICE.md"
for binary in "$base/rastertozjs" "$base/m1132-escl" "$base/$app/Contents/MacOS/"*; do
    test "$(lipo -archs "$binary")" = arm64
    codesign --verify --strict "$binary"
done
codesign --verify --strict "$base/$app"
plutil -lint "$base/local.laserjet.m1132.scan.plist" >/dev/null
/usr/bin/pkgbuild --analyze --root "$work/payload" "$work/components.plist"
plutil -replace 0.BundleIsRelocatable -bool false "$work/components.plist"
/usr/bin/pkgbuild --root "$work/payload" --component-plist "$work/components.plist" \
    --identifier local.laserjet.m1132.usb --version "$version" --install-location /Library/Printers/LaserJetM1132 \
    --ownership recommended --scripts "$project/packaging/scripts" "$work/pkgbuild.pkg"
bash packaging/repack-flat.sh "$work/pkgbuild.pkg" "$base" "$project/packaging/scripts" "$work/driver.pkg"
/usr/sbin/pkgutil --expand-full "$work/driver.pkg" "$work/expanded"
diff -qr "$base" "$work/expanded/Payload"
diff -qr "$project/packaging/scripts" "$work/expanded/Scripts"
codesign --verify --strict "$work/expanded/Payload/$app"
mv "$work/driver.pkg" "$target"
(cd "$project/dist" && shasum -a 256 "${target##*/}" > SHA256SUMS)
