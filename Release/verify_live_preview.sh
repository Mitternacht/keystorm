#!/bin/bash
set -eu

release_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ ${1:-} == --report && $# == 2 ]]; then
    exec python3 -I "$release_dir/verify_live_preview.py" "$2"
elif [[ $# != 0 ]]; then
    echo "Usage: $0 [--report path/to/coordinator.json]" >&2
    exit 2
fi

run_dir=$(mktemp -d "${TMPDIR:-/tmp}/keystorm-live-XXXXXX")
report="$run_dir/live.json"
args=(-project "$release_dir/../Keystorm.xcodeproj" -scheme 'Keystorm Release Benchmarks' -destination 'platform=macOS'
      '-only-testing:KeystormBenchmarks/FinishLatencyTests/syntheticCoordinatorLatency()'
      -parallel-testing-enabled NO -resultBundlePath "$run_dir/tests.xcresult")
if [[ -n "${KEYSTORM_VERIFY_DERIVED_DATA:-}" ]]; then args+=(-derivedDataPath "$KEYSTORM_VERIFY_DERIVED_DATA"); fi
if [[ -n "${KEYSTORM_VERIFY_PACKAGES:-}" ]]; then args+=(-clonedSourcePackagesDirPath "$KEYSTORM_VERIFY_PACKAGES"); fi

export TEST_RUNNER_KEYSTORM_RUN_COORDINATOR_LATENCY=1
export TEST_RUNNER_KEYSTORM_COORDINATOR_LATENCY_COUNT="${TEST_RUNNER_KEYSTORM_COORDINATOR_LATENCY_COUNT:-1}"
export TEST_RUNNER_KEYSTORM_COORDINATOR_LATENCY_OUTPUT="$report"
echo "Test evidence in $run_dir"
if ! xcodebuild test -quiet "${args[@]}"; then
    if [[ -d "$run_dir/tests.xcresult" ]]; then
        xcrun xcresulttool get test-results summary --path "$run_dir/tests.xcresult" |
            python3 -c 'import json, sys; print("\n".join(f["failureText"] for f in json.load(sys.stdin)["testFailures"]))'
    fi
    exit 1
fi

exec python3 -I "$release_dir/verify_live_preview.py" "$report"
