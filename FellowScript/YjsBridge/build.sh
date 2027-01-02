#!/bin/sh
# Bundles yjs for the iOS app. Keep the version equal to the web client's.
set -e
cd "$(dirname "$0")"
OUT=../FellowScript/Resources/yjs-bridge.bundle.js
[ -d node_modules ] || npm install --no-save --no-package-lock yjs@13.6.33 esbuild
npx esbuild entry.js --bundle --minify --format=iife --platform=browser --legal-comments=inline --outfile="$OUT"
