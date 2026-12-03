#!/bin/bash
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
run_dir=${TRACE_RECORDING_OUTPUT_DIR:-/tmp/trace-recording-$(date +%Y%m%d-%H%M%S)}
destination=${TRACE_RECORDING_DESTINATION:-platform=iOS Simulator,name=iPhone 17 Pro}
mkdir -p "$run_dir"

env CLANG_MODULE_CACHE_PATH="$run_dir/module-cache" \
    SWIFTPM_MODULECACHE_OVERRIDE="$run_dir/module-cache" \
    swift run --package-path "$repo_dir" --disable-sandbox \
    --scratch-path "$run_dir/swift-build" FootprintTests > "$run_dir/logic.log" 2>&1

common=(-project "$repo_dir/LifeFootprints.xcodeproj" -scheme LifeFootprints
    -configuration Debug -destination "$destination" -derivedDataPath "$run_dir/build"
    -parallel-testing-enabled NO -collect-test-diagnostics never
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120)

xcodebuild "${common[@]}" -resultBundlePath "$run_dir/unit.xcresult" \
    -only-testing:LifeFootprintsTests/TrajectorySummaryTests \
    -only-testing:LifeFootprintsTests/RecordingDurationTests \
    -only-testing:LifeFootprintsTests/RecordingDurationPersistenceTests \
    -only-testing:LifeFootprintsTests/RecordingAccuracyTests \
    -only-testing:LifeFootprintsTests/ApplicationStorageTests \
    -only-testing:LifeFootprintsTests/LocationJournalTests \
    -only-testing:LifeFootprintsTests/RecordingRecoveryCoordinatorTests \
    -only-testing:LifeFootprintsTests/RecordingMigrationTests \
    -only-testing:LifeFootprintsTests/LocationPipelineTests \
    -only-testing:LifeFootprintsTests/TrackPointBatchWriterTests \
    -only-testing:LifeFootprintsTests/LocationRecoveryPolicyTests \
    -only-testing:LifeFootprintsTests/LocationRuntimeTests \
    -only-testing:LifeFootprintsTests/BackgroundExecutionLeaseTests \
    -only-testing:LifeFootprintsTests/DataManagementServiceTests \
    -only-testing:LifeFootprintsTests/TrackConnectionPolicyTests \
    -only-testing:LifeFootprintsTests/TrajectoryAndHealthTests \
    -only-testing:LifeFootprintsTests/MapStartupTests \
    -only-testing:LifeFootprintsTests/MapLoadingRegressionTests \
    -only-testing:LifeFootprintsTests/Performance245Tests \
    test > "$run_dir/unit.log" 2>&1

if [[ "${TRACE_RECORDING_UI_TESTS:-1}" == "1" ]]; then
    xcodebuild "${common[@]}" -resultBundlePath "$run_dir/ui.xcresult" \
        -only-testing:LifeFootprintsUITests/RecordingFlowUITests \
        -only-testing:LifeFootprintsUITests/SettingsSmokeUITests \
        -only-testing:LifeFootprintsUITests/PerformanceAuditUITests/testMapSurvivesBackgroundSceneTransition \
        test > "$run_dir/ui.log" 2>&1
fi

xcodebuild -project "$repo_dir/LifeFootprints.xcodeproj" -scheme LifeFootprints \
    -configuration Release -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$run_dir/release-build" CODE_SIGNING_ALLOWED=NO \
    build > "$run_dir/release.log" 2>&1

printf 'Recording reliability results: %s\n' "$run_dir"
