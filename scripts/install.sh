#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
app=/Applications/Tuneglass.app
staging="/Applications/Tuneglass-staging-$$.app"
sh "$root/scripts/package.sh" "$staging"
if [ -e "$app" ]; then
    mkdir -p "$HOME/Applications"
    mv "$app" "$HOME/Applications/Tuneglass-backup-$(date +%Y%m%d-%H%M%S)-$$.app"
fi
mv "$staging" "$app"
echo "Installed $app"
