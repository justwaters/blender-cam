#!/bin/bash
# Builds the add-on and runs the tests in each Blender given (default: the installed one).
#   tests/run.sh [path/to/blender ...]
cd "$(dirname "$0")/.." && mkdir -p dist
[ $# -eq 0 ] && set -- /Applications/Blender.app/Contents/MacOS/Blender
"$1" --factory-startup --command extension build --source-dir addon/blendercam --output-dir dist | tail -1
export BCAM_ZIP="$PWD/$(ls -t dist/*.zip | head -1)"
status=0
for blender in "$@"; do
  pids=()
  for test in test_addon test_takes test_person; do
    ( out=$(BLENDER_USER_RESOURCES=$(mktemp -d) "$blender" --factory-startup --python tests/$test.py 2>&1)
      code=$?; echo "== $test"; echo "$out" | grep -v sandbox_extension | tail -${LINES_SHOWN:-12}; exit $code ) & pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || status=1; done
done
exit $status
