#!/usr/bin/env bash
# Build a Pharo image with every Pharo-LLM project loaded.
#
# Usage: scripts/build-image.sh <pharo-version> <image-name> <output-dir>
#   e.g. scripts/build-image.sh 140 Pharo-LLM-P14 dist
#
# The output directory receives the .image, .changes and .sources files, the
# pharo.version file read by Pharo Launcher, and components.txt, which lists
# the commit of each project that was loaded.
#
# Set RUN_TESTS=1 to run the test suites on a copy of the image first.
set -euo pipefail

if [[ $# -ne 3 ]]; then
  sed -n '2,12p' "$0" >&2
  exit 2
fi

PHARO_VERSION=$1
IMAGE_NAME=$2
mkdir -p "$3"
OUTPUT_DIR=$(cd "$3" && pwd)
ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
cd "$WORK_DIR"

curl -fsSL --retry 3 "https://get.pharo.org/64/$PHARO_VERSION" | bash &
image_download=$!
curl -fsSL --retry 3 "https://get.pharo.org/64/vm$PHARO_VERSION" | bash &
vm_download=$!
wait "$image_download"
wait "$vm_download"

./pharo Pharo.image eval --save "Metacello new
  baseline: 'PharoLLM';
  repository: 'tonel://$ROOT_DIR/src';
  onConflict: [ :e | e useIncoming ];
  onUpgrade: [ :e | e useIncoming ];
  load" 2>&1 | tee load.log

# A load can end without an error and still miss a project: check each one.
./pharo Pharo.image eval "#( ChatPharo AILlamaLibrary MCP ACPClient HfRepoId ) do: [ :each |
  (Smalltalk globals keys anySatisfy: [ :name | name beginsWith: each ])
    ifFalse: [ self error: each , ' is missing from the image' ] ]"

# When an image starts on another operating system, Pharo recompiles every FFI
# structure. One that was never compiled gets its class variables at that moment,
# before the source files are open again, and the image fails to start with
# "primitive #getPosition: in File class failed". Compile them all now.
./pharo Pharo.image eval --save "ExternalStructure recompileStructures"

# Check it on a copy: pretend that it was saved on another operating system,
# with its source files open, then start it.
mkdir other-platform
cp Pharo.image Pharo.changes ./*.sources other-platform/
(
  cd other-platform
  ../pharo Pharo.image eval --save "Object comment.
    ExternalStructure classVarNamed: #PreviousPlatform put: 'another platform'"
  ../pharo Pharo.image eval "'The image starts on another platform'"
)
rm -rf other-platform

if [[ "${RUN_TESTS:-0}" == 1 ]]; then
  # On copies, so that nothing the tests do ends up in the released image.
  # Each suite has its own copy, which lets them run at the same time.
  run_suite() {
    mkdir "$1"
    cp Pharo.image Pharo.changes ./*.sources "$1/"
    (cd "$1" && ../pharo Pharo.image test --no-xterm \
      --fail-on-failure --fail-on-error "$2") > "$1.log" 2>&1
  }
  run_suite tests-chatpharo 'AI-ChatPharo.*' &
  chatpharo_tests=$!
  run_suite tests-others 'AI-PharoInfer.*|LLM-.*' &
  others_tests=$!

  failed=0
  wait "$chatpharo_tests" || failed=1
  wait "$others_tests" || failed=1
  if [[ $failed == 1 ]]; then
    cat tests-*.log
    echo "The tests failed, no image was produced." >&2
    exit 1
  fi
  grep -ah ' run, ' tests-*.log
fi

cp Pharo.image "$OUTPUT_DIR/$IMAGE_NAME.image"
cp Pharo.changes "$OUTPUT_DIR/$IMAGE_NAME.changes"
cp ./*.sources "$OUTPUT_DIR/"
printf '%s\n' "$PHARO_VERSION" > "$OUTPUT_DIR/pharo.version"
grep -aoE 'pharo-llm/[a-z-]+\.git\[[^]]+\]\([0-9a-f]+\)' load.log | sort -u |
  sed -E 's/^(.*)\.git\[(.*)\]\((.*)\)$/\1 \2 \3/' > "$OUTPUT_DIR/components.txt"

ls -lh "$OUTPUT_DIR"
cat "$OUTPUT_DIR/components.txt"
