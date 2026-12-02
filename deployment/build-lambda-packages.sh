#!/usr/bin/env bash
# Zips the two Lambda functions into deployment/dist/
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=deployment/dist
rm -rf "$OUT" && mkdir -p "$OUT"
(cd source/backend/todo_api && zip -q -X "../../../$OUT/todo_api.zip" app.py)
(cd source/backend/stream_processor && zip -q -X "../../../$OUT/stream_processor.zip" app.py)
ls -l "$OUT"
