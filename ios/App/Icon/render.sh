#!/usr/bin/env bash
# Draws the app icon and renders the three iOS appearances into the asset
# catalog: default, dark and tinted (grayscale; iOS applies the tint).
# Run from anywhere: ios/App/Icon/render.sh
#
# The icon is a circle split in two halves, the computer's and the phone's,
# with one tick across the gap: two copies, one truth.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../OrgTaskSync/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$out"

# $1 file, $2 background, $3 left half, $4 right half, $5 tick on the left
# half, $6 tick on the right half. Each half is shifted 10 px out from the
# centre, and so is its part of the tick, so the tick lines up across the gap.
svg() {
  local tick='points="362,520 466,622 676,400" fill="none" stroke-width="78" stroke-linecap="round" stroke-linejoin="round"'
  cat >"$here/$1.svg" <<SVG
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <clipPath id="L"><path d="M502,212 A300,300 0 0 0 502,812 Z"/></clipPath>
    <clipPath id="R"><path d="M522,212 A300,300 0 0 1 522,812 Z"/></clipPath>
  </defs>
  <rect width="1024" height="1024" fill="$2"/>
  <g clip-path="url(#L)">
    <circle cx="502" cy="512" r="300" fill="$3"/>
    <polyline $tick stroke="$5" transform="translate(-10,0)"/>
  </g>
  <g clip-path="url(#R)">
    <circle cx="522" cy="512" r="300" fill="$4"/>
    <polyline $tick stroke="$6" transform="translate(10,0)"/>
  </g>
</svg>
SVG
}

ink='#17212A'
cream='#F1E9D8'
# A deeper teal than the concept's #3C6A61, so the icon stands apart from
# light teal wallpapers.
svg AppIcon '#2E5C53' "$ink" "$cream" "$cream" "$ink"
# On a near-black background an ink half would vanish, so the teal moves
# into the left half.
svg AppIcon-dark '#101614' '#3F7A6E' "$cream" "$cream" '#101614'
svg AppIcon-tinted '#000000' '#5A5A5A' '#FFFFFF' '#FFFFFF' '#000000'

for name in AppIcon AppIcon-dark AppIcon-tinted; do
  nix run --inputs-from "$here/../../.." nixpkgs#resvg -- \
    "$here/$name.svg" "$out/$name.png"
  # iOS wants app icons opaque, with no alpha channel.
  nix run --inputs-from "$here/../../.." nixpkgs#imagemagick -- \
    "$out/$name.png" -background black -alpha remove -alpha off "PNG24:$out/$name.png"
done
