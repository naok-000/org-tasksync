#!/usr/bin/env bash
# Draws the app icon and renders the three iOS appearances into the asset
# catalog: default, dark and tinted (grayscale; iOS applies the tint).
# Run from anywhere: ios/App/Icon/render.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../OrgTaskSync/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$out"

# $1 file, $2 background fill, $3 glyph fill, $4.. extra <defs>
svg() {
  cat >"$here/$1.svg" <<SVG
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#3CCB8F"/>
      <stop offset="1" stop-color="#0E7A66"/>
    </linearGradient>
    <linearGradient id="glyph" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#5BE3A8"/>
      <stop offset="1" stop-color="#22A884"/>
    </linearGradient>
  </defs>
  <rect width="1024" height="1024" fill="$2"/>
  <g fill="none" stroke="$3" stroke-width="64" stroke-linecap="round">
    <path d="M230.1 409.4 A300 300 0 0 1 766.8 353.3"/>
    <path d="M793.9 614.6 A300 300 0 0 1 257.2 670.7"/>
  </g>
  <g fill="$3">
    <path d="M806.8 422.6 L831.8 315.8 L701.8 390.8 Z"/>
    <path d="M217.2 601.4 L192.2 708.2 L322.2 633.2 Z"/>
  </g>
  <path d="M392 522 L472 602 L632 432" fill="none" stroke="$3"
        stroke-width="76" stroke-linecap="round" stroke-linejoin="round"/>
</svg>
SVG
}

svg AppIcon 'url(#bg)' '#FFFFFF'
svg AppIcon-dark '#0F1A17' 'url(#glyph)'
svg AppIcon-tinted '#000000' '#FFFFFF'

for name in AppIcon AppIcon-dark AppIcon-tinted; do
  nix run --inputs-from "$here/../../.." nixpkgs#resvg -- \
    "$here/$name.svg" "$out/$name.png"
  # iOS wants app icons opaque, with no alpha channel.
  nix run --inputs-from "$here/../../.." nixpkgs#imagemagick -- \
    "$out/$name.png" -background black -alpha remove -alpha off "PNG24:$out/$name.png"
done
