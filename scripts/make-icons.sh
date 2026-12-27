#!/usr/bin/env bash
# Regenerate the one raster asset from its SVG master:
#   Assets/AppIcon/AppIcon.svg -> Assets/AppIcon/AppIcon.icns
#
# The menu-bar dial is drawn in code (Sources/MenuBarIcon.swift) and the menu header shows
# AppIcon.icns itself, so neither needs an asset of its own.
# Called by ./build.sh; safe to run on its own.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "${script_dir}/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

echo "building the SVG renderer…"
swiftc -O -o "${work}/svg-render" "${script_dir}/make-icons.swift" -framework AppKit -framework WebKit

echo "rendering the app icon…"
iconset="${work}/AppIcon.iconset"
mkdir -p "${iconset}"
# iconutil's required names: <size> and <size>@2x.
while IFS=: read -r pixels name; do
  [[ -n "${pixels}" ]] || continue
  "${work}/svg-render" "${repo_dir}/Assets/AppIcon/AppIcon.svg" "${pixels}" "${iconset}/${name}.png"
done <<'EOF'
16:icon_16x16
32:icon_16x16@2x
32:icon_32x32
64:icon_32x32@2x
128:icon_128x128
256:icon_128x128@2x
256:icon_256x256
512:icon_256x256@2x
512:icon_512x512
1024:icon_512x512@2x
EOF

iconutil -c icns "${iconset}" -o "${repo_dir}/Assets/AppIcon/AppIcon.icns"
echo "wrote ${repo_dir}/Assets/AppIcon/AppIcon.icns"
