#!/bin/bash
set -euo pipefail
export LC_ALL=C COPYFILE_DISABLE=1

original=$1
payload=$2
scripts=$3
result=$4
scratch=$(mktemp -d "${TMPDIR:-/tmp}/laserjet-flat.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

/usr/bin/xar -xf "$original" -C "$scratch"

# pkgbuild records AppleDouble files and their extended attributes even when
# COPYFILE_DISABLE is set. Keep its receipt entries for the real payload files.
/usr/bin/lsbom "$scratch/Bom" |
    /usr/bin/awk -F '\t' '$1 !~ /(^|\/)\._/' > "$scratch/receipt-files"
/usr/bin/mkbom -i "$scratch/receipt-files" "$scratch/Bom.new"
mv "$scratch/Bom.new" "$scratch/Bom"
entry_count=$(/usr/bin/awk 'END { print NR }' "$scratch/receipt-files")
/usr/bin/sed "s/numberOfFiles=\"[0-9][0-9]*\"/numberOfFiles=\"$entry_count\"/" \
    "$scratch/PackageInfo" > "$scratch/PackageInfo.new"
/usr/bin/grep -Fq "numberOfFiles=\"$entry_count\"" "$scratch/PackageInfo.new"
mv "$scratch/PackageInfo.new" "$scratch/PackageInfo"

write_cpio() {
    /usr/bin/tar -czf "$2" --format odc --uid 0 --gid 0 \
        --no-mac-metadata --no-xattrs --no-acls --no-fflags -C "$1" .
}
write_cpio "$payload" "$scratch/Payload"
write_cpio "$scripts" "$scratch/Scripts"

# Installer reads the gzip-cpio members directly. Store them in XAR without
# a second layer of compression and omit local filesystem properties.
(
    cd "$scratch"
    /usr/bin/xar -cf "$result" --distribution --compression none Bom Payload Scripts PackageInfo
)
/usr/bin/xar -f "$result" --dump-toc="$scratch/toc.xml"
if /usr/bin/grep -Eq '<(uid|gid|user|group|ea|inode|deviceno)>' "$scratch/toc.xml"; then
    echo 'Unexpected filesystem metadata in package TOC.' >&2
    exit 1
fi
