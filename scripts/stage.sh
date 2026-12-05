#!/usr/bin/env bash
# Build in isolation. Never changes current, Compose services, or upstream checkout.
set -Eeuo pipefail
repo_dir=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_dir"
revision=$(python3 -c 'import json; print(json.load(open("upstream.lock.json"))["revision"])')
upstream=$(python3 -c 'import json; print(json.load(open("upstream.lock.json"))["upstream"])')
source_dir=; assets_from=; release_assets=0; stage_name=$(date +%Y%m%d-%H%M%S)
while (($#)); do
  case "$1" in
    --revision) revision=${2:?}; shift 2;;
    --source) source_dir=${2:?}; shift 2;;
    --assets-from) assets_from=${2:?}; shift 2;;
    --release-assets) release_assets=1; shift;;
    --name) stage_name=${2:?}; shift 2;;
    *) echo "Usage: bash scripts/stage.sh [--revision FULL_SHA] [--source CLEAN_CHECKOUT] [--assets-from RUNTIME] [--release-assets] [--name NAME]" >&2; exit 2;;
  esac
done
[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || { echo 'A full pinned revision is required' >&2; exit 2; }
[[ "$stage_name" =~ ^[a-zA-Z0-9_-]+$ ]] || exit 2
command -v git >/dev/null; command -v python3 >/dev/null; docker compose version >/dev/null
if [[ -z "$source_dir" ]]; then
  source_dir="$repo_dir/state/upstream/$revision"
  if [[ ! -d "$source_dir/.git" ]]; then
    mkdir -p "$source_dir"
    git -C "$source_dir" init -q
    git -C "$source_dir" remote add origin "$upstream"
    git -C "$source_dir" fetch --depth=1 origin "$revision"
    git -C "$source_dir" checkout --detach FETCH_HEAD
  fi
fi
source_dir=$(realpath "$source_dir")
if [[ -n "$assets_from" ]]; then assets_from=$(realpath "$assets_from"); fi
asset_mode=allow-shrink
if ((release_assets)); then
  [[ -n "$assets_from" && -s "$assets_from/data/assets.json" && -s "$assets_from/data/local-fx.json" ]] || { echo 'Pass official release assets with --assets-from' >&2; exit 2; }
  asset_mode=add-only
fi
[[ $(git -C "$source_dir" rev-parse HEAD) == "$revision" ]] || { echo 'Clean checkout revision mismatch' >&2; exit 1; }
git -C "$source_dir" diff --quiet HEAD --
stage_dir="$repo_dir/state/stages/$stage_name"
[[ ! -e "$stage_dir" ]] || { echo 'Stage already exists; use a new name' >&2; exit 1; }
mkdir -p "$stage_dir"
exec > >(tee "$stage_dir/build.log") 2>&1
printf '%s\n' "$revision" > "$stage_dir/UPSTREAM_REVISION"
git clone --shared "$source_dir" "$stage_dir/source"
cd "$stage_dir/source"
git apply --check "$repo_dir/patches/modpack-code.patch"
git apply "$repo_dir/patches/modpack-code.patch"
if [[ -n "$assets_from" ]]; then
  assets_from=$(realpath "$assets_from")
  for dir in public/assets public/fonts .cache; do
    if [[ -d "$assets_from/$dir" ]]; then mkdir -p "$(dirname "$dir")"; cp -a "$assets_from/$dir" "$dir"; fi
  done
  for file in local-assets.json local-fx.json; do
    if [[ -f "$assets_from/data/$file" ]]; then cp -a "$assets_from/data/$file" "data/$file"; fi
  done
  if ((release_assets)); then
    cp -a "$assets_from/data/assets.json" data/assets.json
  fi
fi
if [[ -d "$repo_dir/mods/assets/public/art" ]]; then
  mkdir -p "$stage_dir/source/public/art"
  cp -a "$repo_dir/mods/assets/public/art/." "$stage_dir/source/public/art/"
fi
# Generate only the art inputs in the candidate, then restore the original native content.
build_memory=${BUILD_MEMORY:-768m}
docker run --rm --ulimit core=0 --user "$(id -u):$(id -g)" --memory "$build_memory" -e SP_LELE_ASSET_MODE="$asset_mode" -e HOME=/tmp -e npm_config_cache=/tmp/npm-cache -e NODE_OPTIONS=--max-old-space-size=512 \
 --mount "type=bind,src=$stage_dir,dst=/stage" --mount "type=bind,src=$source_dir,dst=/baseline,readonly" --mount "type=bind,src=$repo_dir,dst=/mod,readonly" -w /stage/source node:22-alpine \
 sh -c 'npm ci --omit=dev && node /mod/mods/rhine/generate-data.mjs /stage/source /baseline && node /mod/mods/rhine/generate-rounds.mjs /stage/source && node /mod/mods/rhine/refresh-data.mjs /stage/source && node /mod/mods/rhine/aphris/generate-data.mjs /stage/source && node /mod/mods/party/generate-data.mjs /stage/source && node /mod/mods/recruits/generate-data.mjs /stage/source && node tools/fetch-assets.mjs --refresh-index ${SP_LELE_ASSET_MODE:+--$SP_LELE_ASSET_MODE} && node /mod/scripts/check-required-assets.mjs /stage/source && node tools/fetch-rhine-assets.mjs && node tools/fetch-kazdel-assets.mjs && node tools/fetch-custom-assets.mjs && node tools/fetch-recruits-assets.mjs && node tools/fetch-relic-icons.mjs && node /mod/scripts/finalize-plugin-host.mjs /stage/source /baseline && node /mod/scripts/install-plugins.mjs /stage/source && node --test test/lele-plugins.test.js test/lobby-plugins.test.js test/plugins/contentSet.test.js test/render/unitview.test.js test/ui/inspect-range.test.js'
git -C "$repo_dir" rev-parse HEAD > "$stage_dir/MODKIT_REVISION"
chmod -R a+rX "$stage_dir/source"
touch "$stage_dir/READY"
printf '\nCandidate ready: %s\nActivate separately: bash scripts/activate.sh %s\n' "$stage_dir" "$stage_name"
