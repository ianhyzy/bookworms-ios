#!/usr/bin/env bash
# Packages the Mac-only local Qwen3.5-2B base model (`qwen35_2b_vis_bf16`) into an Apple-Hosted
# Background Assets archive (.aar) with an `onDemand` download policy.
#
# Usage:
#   script/package-mac-model.sh [--source <qwen35_2b_vis_bf16 dir>] [--out <output.aar>]
#
# Defaults:
#   --source  ../spine-model/outputs/stage1/mac_package/qwen35_2b_vis_bf16
#   --out     .local/asset-packs/gay.ian.Bookworms.mac-spine-model-qwen35-2b-v1.aar
#
# Local testing with xcrun ba-serve (development-signed Mac build):
#   1. Serve the packaged archive locally:
#        xcrun ba-serve serve .local/asset-packs/gay.ian.Bookworms.mac-spine-model-qwen35-2b-v1.aar \
#            --asset-pack-versions 1 --host localhost --port 64400
#   2. Point Background Assets on this Mac at the local server:
#        xcrun ba-serve url-override https://localhost:64400
#   3. Clear the override when finished:
#        xcrun ba-serve url-override --clear
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
ASSET_PACK_ID="gay.ian.Bookworms.mac-spine-model-qwen35-2b-v1"
VARIANT_DIR="qwen35_2b_vis_bf16"
SOURCE_DIR="$ROOT_DIR/../spine-model/outputs/stage1/mac_package/$VARIANT_DIR"
OUT_PATH="$ROOT_DIR/.local/asset-packs/$ASSET_PACK_ID.aar"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source)
            SOURCE_DIR="${2-}"
            shift 2
            ;;
        --out)
            OUT_PATH="${2-}"
            shift 2
            ;;
        -h|--help)
            sed -n '/^# /s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [[ ! -d "$SOURCE_DIR" ]]; then
    echo "Model source directory not found: $SOURCE_DIR" >&2
    exit 1
fi
SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd -P)"

REQUIRED_FILES=(
    "config.json"
    "model.safetensors"
    "model.safetensors.index.json"
    "chat_template.jinja"
    "preprocessor_config.json"
    "processor_config.json"
    "tokenizer.json"
    "tokenizer_config.json"
    "video_preprocessor_config.json"
    "vocab.json"
)
for file in "${REQUIRED_FILES[@]}"; do
    if [[ ! -f "$SOURCE_DIR/$file" ]]; then
        echo "Missing required model file: $SOURCE_DIR/$file" >&2
        exit 1
    fi
done

mkdir -p "$(dirname "$OUT_PATH")"
OUT_PATH="$(cd "$(dirname "$OUT_PATH")" && pwd -P)/$(basename "$OUT_PATH")"
SOURCE_PARENT="$(dirname "$SOURCE_DIR")"
SOURCE_BASENAME="$(basename "$SOURCE_DIR")"
TMP_MANIFEST="$(mktemp "${TMPDIR:-/tmp}/bookworms-ba-manifest.XXXXXX.json")"
trap 'rm -f "$TMP_MANIFEST"' EXIT

cat > "$TMP_MANIFEST" <<JSON
{
  "assetPackID": "$ASSET_PACK_ID",
  "downloadPolicy": {
    "onDemand": {}
  },
  "fileSelectors": [
    {
      "directorySource": "$SOURCE_BASENAME",
      "directoryDestination": "$VARIANT_DIR"
    }
  ],
  "platforms": [
    "macOS"
  ]
}
JSON

echo "Evaluating manifest for $ASSET_PACK_ID..."
(cd "$SOURCE_PARENT" && xcrun ba-package evaluate "$TMP_MANIFEST" >/dev/null)

echo "Packaging $SOURCE_DIR -> $OUT_PATH..."
rm -f "$OUT_PATH"
(cd "$SOURCE_PARENT" && xcrun ba-package package "$TMP_MANIFEST" --output-path "$OUT_PATH")

SIZE_BYTES="$(stat -f%z "$OUT_PATH")"
SIZE_MIB="$(awk "BEGIN { printf \"%.2f\", $SIZE_BYTES / 1048576 }")"
echo "Packaged $OUT_PATH ($SIZE_MIB MiB)"
echo "Next (local test): xcrun ba-serve serve \"$OUT_PATH\" --asset-pack-versions 1 --host localhost --port 64400"
echo "Next (upload):     script/release.sh asset-pack \"$OUT_PATH\" <apple-id>"
