#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
revision=$(cat RipdpiKit.revision)
[[ $revision =~ ^[0-9a-f]{40}$ ]] || exit 2
mkdir -p .build
source_dir="$root/.build/RIPDPI"
if [[ ! -e "$source_dir/.git" ]]; then
    git init -q "$source_dir"
    git -C "$source_dir" remote add origin https://github.com/po4yka/RIPDPI.git
fi
if ! git -C "$source_dir" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$source_dir" fetch --depth=1 origin "$revision"
fi
git -C "$source_dir" checkout --detach "$revision"
git -C "$source_dir" submodule update --init --depth=1 native/rust/network
cd "$source_dir"
if [[ -n $(git status --porcelain --untracked-files=normal -- apple/RipdpiKit native/rust scripts/native/ios-package.sh) ]]; then
    echo "The local engine sources differ from the pinned revision." >&2
    exit 1
fi
bash scripts/native/ios-package.sh
cd build/ios
shasum -a 256 -c RipdpiKit.zip.sha256
stage=$(mktemp -d "$root/.build/kit.XXXXXX")
trap 'rm -rf "$stage"' EXIT
unzip -q RipdpiKit.zip -d "$stage"
printf '%s\n' "$revision" > "$stage/RipdpiKit/.revision"
if [[ -d "$root/.build/RipdpiKit" ]]; then
    mv "$root/.build/RipdpiKit" "$stage/previous"
fi
mv "$stage/RipdpiKit" "$root/.build/"
