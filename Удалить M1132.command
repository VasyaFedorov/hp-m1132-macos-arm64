#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
if (( EUID != 0 )); then exec /usr/bin/sudo /bin/bash "$0"; fi
receipt=local.laserjet.m1132.usb
label=local.laserjet.m1132.scan
queue=HP_LaserJet_M1132_USB
base=/Library/Printers/LaserJetM1132
app='/Applications/Сканер HP M1132.app'
agent="/Library/LaunchAgents/$label.plist"
if ! pkgutil --pkg-info "$receipt" >/dev/null 2>&1; then
    echo 'Установленный пакет M1132 не зарегистрирован.'
    exit 1
fi
if [[ -L "$base" || -d "$base" && $(cd -P -- "$base" && pwd -P) != "$base" ]]; then
    echo "Каталог пакета заменён ссылкой: $base" >&2
    exit 1
fi
cupsctl >/dev/null || { echo 'Не удалось прочитать конфигурацию CUPS.' >&2; exit 1; }
if lpstat -p "$queue" >/dev/null 2>&1 && grep -Fq "$base/rastertozjs" "/etc/cups/ppd/$queue.ppd"; then
    jobs=$(lpstat -W not-completed -o "$queue") || { echo 'Не удалось проверить задания.' >&2; exit 1; }
    if [[ -n "$jobs" ]]; then
        echo 'В очереди есть задания. Завершите или отмените их перед удалением.' >&2
        exit 1
    fi
    lpadmin -x "$queue"
fi
# Fast user switching can leave several GUI domains running.
while read -r uid; do
    if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
        launchctl bootout "gui/$uid/$label"
    fi
done < <(ps -axo uid= | sort -nu)
if [[ -L "$app" && $(readlink "$app") == "$base/${app##*/}" ]]; then rm "$app"; fi
if [[ -f "$agent" ]] && cmp -s "$base/$label.plist" "$agent"; then rm "$agent"; fi
# pkgutil paths are relative to the receipt's install location.
inside_payload() {
    local parent=${1%/*}
    while [[ "$parent" != "$base" ]]; do
        [[ "$parent" == "$base/"* && ! -L "$parent" ]] || return 1
        parent=${parent%/*}
    done
}
paths=$(pkgutil --only-files --files "$receipt")
while IFS= read -r relative; do
    [[ -n "$relative" && "$relative" != /* && "$relative" != . && "$relative" != *"../"* ]] || continue
    path="$base/${relative#./}"
    if inside_payload "$path"; then rm -f -- "$path"; fi
done <<< "$paths"
dirs=$(pkgutil --only-dirs --files "$receipt" | sort -r)
while IFS= read -r relative; do
    [[ -n "$relative" && "$relative" != . && "$relative" != /* && "$relative" != *"../"* ]] || continue
    path="$base/${relative#./}"
    if inside_payload "$path"; then
        if [[ -L "$path" ]]; then rm -f -- "$path"
        elif [[ -d "$path" && -z $(ls -A "$path") ]]; then rmdir "$path"
        fi
    fi
done <<< "$dirs"
if [[ -d "$base" && -z $(ls -A "$base") ]]; then rmdir "$base"; fi
pkgutil --forget "$receipt"
echo 'Компоненты пакета и его служба удалены.'
