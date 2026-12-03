#!/bin/bash
set -euo pipefail
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
run_dir=${TRACE_BENCH_OUTPUT_DIR:-/tmp/trace-performance-$(date +%Y%m%d-%H%M%S)}
destination=${TRACE_BENCH_DESTINATION:-platform=iOS Simulator,name=iPhone 17 Pro}
mkdir -p "$run_dir"
excluded_sources=()
for source_file in "$repo_dir"/LifeFootprintsTests/*.swift; do
    source_name=${source_file##*/}
    if [[ "$source_name" != PerformanceComparisonTests.swift ]]; then
        excluded_sources+=("$source_name")
    fi
done
# Existing Debug-only unit tests cannot compile against a Release app module.
# Restrict source compilation for this benchmark invocation without modifying them.
xcodebuild -project "$repo_dir/LifeFootprints.xcodeproj" \
    -scheme TracePerformanceComparison -configuration Release \
    -destination "$destination" -derivedDataPath /tmp/trace-perf-comparison \
    -resultBundlePath "$run_dir/results.xcresult" \
    -only-testing:LifeFootprintsTests/PerformanceComparisonTests \
    ENABLE_TESTABILITY=YES "EXCLUDED_SOURCE_FILE_NAMES=${excluded_sources[*]}" \
    test > "$run_dir/build-and-test.log" 2>&1
printf 'Benchmark results: %s\n' "$run_dir"
rg '^PERF_COMPARISON ' "$run_dir/build-and-test.log"
