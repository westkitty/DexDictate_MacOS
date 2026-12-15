#!/bin/bash
# Pre-install backup of the working DexDictate installation on this Mac.
#
# Read-only on the installed app and its data: it only COPIES into a new folder
# ($HOME/DexDictate-backup-<timestamp> by default). It never quits, moves, replaces
# or deletes anything, never installs, never uses sudo, and never touches TCC.
#
# Captures: installed bundle (signature preserved), executable SHA-256, version,
# signing identity, both preference domains, ~/Library/Application Support/DexDictate
# (Whisper/Moonshine models, history, session health, benchmarks, diagnostics) and
# ~/Library/Application Support/FluidAudio/Models (Nemotron/Parakeet models).
# Then verifies the copies by hash and writes ROLLBACK.txt with exact restore commands.
#
# Usage: scripts/macbook_backup.sh [--dry-run] [--dest DIR]
set -euo pipefail

DRY_RUN=0
DEST=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --dest) DEST="${2:?--dest needs a directory}"; shift ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

[ "$(uname -s)" = "Darwin" ] || { echo "This script must run on the Mac." >&2; exit 1; }

BUNDLE_ID="com.westkitty.dexdictate.macos"
PREF_DOMAINS=("$BUNDLE_ID" "$BUNDLE_ID.smartcleanup")
APP_SUPPORT="$HOME/Library/Application Support"
DATA_DIRS=("$APP_SUPPORT/DexDictate" "$APP_SUPPORT/FluidAudio/Models")
DEST="${DEST:-$HOME/DexDictate-backup-$(date +%Y%m%dT%H%M%S)}"

# Locate installed copies (reports every one found; backs up each).
APPS=()
for candidate in "/Applications/DexDictate.app" "$HOME/Applications/DexDictate.app"; do
    [ -d "$candidate" ] && APPS+=("$candidate")
done
if [ "${#APPS[@]}" -eq 0 ]; then
    echo "No installed DexDictate.app found in /Applications or ~/Applications." >&2
    exit 1
fi
[ "${#APPS[@]}" -gt 1 ] && echo "NOTE: ${#APPS[@]} installed copies found; all will be backed up."

kib_of() { du -sk "$1" 2>/dev/null | awk '{print $1}'; }

need_kib=0
echo "== Plan"
for app in "${APPS[@]}"; do
    size=$(kib_of "$app"); need_kib=$((need_kib + size))
    printf '  app   %8d MiB  %s\n' $((size / 1024)) "$app"
done
for dir in "${DATA_DIRS[@]}"; do
    if [ -d "$dir" ]; then
        size=$(kib_of "$dir"); need_kib=$((need_kib + size))
        printf '  data  %8d MiB  %s\n' $((size / 1024)) "$dir"
    else
        printf '  data  (absent)       %s\n' "$dir"
    fi
done
for domain in "${PREF_DOMAINS[@]}"; do
    if defaults read "$domain" >/dev/null 2>&1; then
        echo "  prefs present        $domain"
    else
        echo "  prefs (absent)       $domain"
    fi
done

dest_parent="$(dirname "$DEST")"
free_kib=$(df -Pk "$dest_parent" | awk 'NR==2 {print $4}')
# Require the backup size plus 20% and at least 2 GiB left over afterwards.
required_kib=$((need_kib + need_kib / 5 + 2 * 1024 * 1024))
printf '  need  %8d MiB (incl. margin), free %d MiB on %s\n' \
    $((required_kib / 1024)) $((free_kib / 1024)) "$dest_parent"
if [ "$free_kib" -lt "$required_kib" ]; then
    echo "ABORT: not enough free space for a safe backup." >&2
    exit 1
fi
echo "  dest  $DEST"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "Dry run: nothing copied."
    exit 0
fi

[ -e "$DEST" ] && { echo "ABORT: $DEST already exists." >&2; exit 1; }
mkdir -p "$DEST"
MANIFEST="$DEST/MANIFEST.txt"
{
    echo "DexDictate backup $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "host: $(scutil --get ComputerName 2>/dev/null || hostname)"
    echo "macOS: $(sw_vers -productVersion) ($(uname -m))"
} > "$MANIFEST"

i=0
for app in "${APPS[@]}"; do
    i=$((i + 1))
    out="$DEST/app$i"
    mkdir -p "$out"
    echo "== Backing up $app"
    plist="$app/Contents/Info.plist"
    exe_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"
    exe="$app/Contents/MacOS/$exe_name"
    {
        echo ""
        echo "[app$i] $app"
        echo "version: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist"))"
        echo "executable sha256: $(shasum -a 256 "$exe" | awk '{print $1}')"
    } >> "$MANIFEST"
    codesign -dvv "$app" > "$out/codesign.txt" 2>&1 || true
    codesign -d --entitlements - "$app" > "$out/entitlements.txt" 2>&1 || true
    grep -E '^(Authority|TeamIdentifier|CDHash|Identifier|Signature)' "$out/codesign.txt" | sed 's/^/  /' >> "$MANIFEST" || true
    ditto "$app" "$out/DexDictate.app"
    orig_hash="$(shasum -a 256 "$exe" | awk '{print $1}')"
    copy_hash="$(shasum -a 256 "$out/DexDictate.app/Contents/MacOS/$exe_name" | awk '{print $1}')"
    [ "$orig_hash" = "$copy_hash" ] || { echo "ABORT: executable hash mismatch after copy." >&2; exit 1; }
    codesign --verify --deep --strict "$out/DexDictate.app" >> "$out/codesign.txt" 2>&1 \
        && echo "  copy signature: valid" >> "$MANIFEST" \
        || echo "  copy signature: VERIFY FAILED (see codesign.txt)" >> "$MANIFEST"
    echo "$app" > "$out/ORIGINAL_PATH"
done

mkdir -p "$DEST/preferences"
for domain in "${PREF_DOMAINS[@]}"; do
    if defaults read "$domain" >/dev/null 2>&1; then
        defaults export "$domain" "$DEST/preferences/$domain.plist"
        echo "prefs exported: $domain" >> "$MANIFEST"
    fi
done

mkdir -p "$DEST/data"
for dir in "${DATA_DIRS[@]}"; do
    [ -d "$dir" ] || continue
    rel="${dir#"$APP_SUPPORT/"}"
    echo "== Copying $dir"
    mkdir -p "$DEST/data/$(dirname "$rel")"
    ditto "$dir" "$DEST/data/$rel"
    src_count=$(find "$dir" -type f | wc -l | tr -d ' ')
    dst_count=$(find "$DEST/data/$rel" -type f | wc -l | tr -d ' ')
    [ "$src_count" = "$dst_count" ] || { echo "ABORT: file count mismatch for $dir ($src_count vs $dst_count)." >&2; exit 1; }
    echo "data copied: $rel ($src_count files, $(kib_of "$dir") KiB)" >> "$MANIFEST"
done

# Hash every backed-up model/data file so a later restore can be verified.
(cd "$DEST" && find data -type f -print0 | xargs -0 shasum -a 256) > "$DEST/data.sha256"

cat > "$DEST/ROLLBACK.txt" <<EOF
Restore this backup (quit DexDictate first: menu bar icon > Quit):

EOF
i=0
for app in "${APPS[@]}"; do
    i=$((i + 1))
    cat >> "$DEST/ROLLBACK.txt" <<EOF
  rm -rf "$app" && ditto "$DEST/app$i/DexDictate.app" "$app"
EOF
done
for domain in "${PREF_DOMAINS[@]}"; do
    [ -f "$DEST/preferences/$domain.plist" ] && \
        echo "  defaults import $domain \"$DEST/preferences/$domain.plist\"" >> "$DEST/ROLLBACK.txt"
done
for dir in "${DATA_DIRS[@]}"; do
    rel="${dir#"$APP_SUPPORT/"}"
    [ -d "$DEST/data/$rel" ] && \
        echo "  rm -rf \"$dir\" && ditto \"$DEST/data/$rel\" \"$dir\"" >> "$DEST/ROLLBACK.txt"
done
cat >> "$DEST/ROLLBACK.txt" <<EOF

Verify after restoring:
  (cd "$DEST" && shasum -a 256 -c data.sha256 >/dev/null && echo backup intact)
  shasum -a 256 "<restored app>/Contents/MacOS/DexDictate"   # compare with MANIFEST.txt

If the signing identity differs from MANIFEST.txt, macOS may ask again for
Microphone, Accessibility, Speech Recognition and Automation access.
EOF

echo ""
cat "$MANIFEST"
echo ""
echo "Backup complete: $DEST"
echo "Rollback commands: $DEST/ROLLBACK.txt"
