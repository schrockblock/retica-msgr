#!/bin/bash
# The comprehensive scenario run (docs/comprehensive-tests.md): every suite that holds a test
# carrying `.comprehensive`, each as its own process, at most PROCESSES at a time (ruling S35), the
# longest first, with RETICAMSGR_COMPREHENSIVE=1 so the gated tests run. One log per suite,
# `<log-dir>/<Suite>.log`. Build the tests first:
#   swift build --build-tests --package-path ReTiCAMsgrCore --scratch-path <scratch>
#
# Usage: scripts/comprehensive/run.sh <log-dir> [suite ...]
#   With no suites, every comprehensive suite runs. A mixed suite (some tests kept in the main run)
#   runs whole: its main-run tests run again here.
# Env: SCRATCH    the build's --scratch-path (default: ReTiCAMsgrCore/.build)
#      PROCESSES  suites at once (default 9).
set -u
dir=$1
shift
here=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${SCRATCH:-$here/ReTiCAMsgrCore/.build}
processes=${PROCESSES:-9}
export RETICAMSGR_COMPREHENSIVE=1

# Longest first (the last recorded run's walls, docs/comprehensive-tests.md).
all=(
  AppSizeOff AppTransitionsLANToHub AppSizeSplitMailbox AppTransitionsHubAndLANSettings
  AppTransitionsHubToLAN AppTransitionsListenerToLAN AppTransitionsLANToListener
  AppTransitionsListenerSettings AppTransitionsListenerToHub AppTransitionsRelaunchFromLAN
  AppTransitionsHubToListener AppTransitionsWakesMidSend AppTransitionsChangeNetwork
  AppTransitionsRelaunchFromListener AppTransitionsUnannounced AppHubFaultScenarioTests
  AppTransitionsRelaunchFromHub AppTransitionsOrphanKilledFromListener AppTransitionsBobChangesNetwork
  AppTransitionsOrphanKilledFromLAN AppTransitionsOrphanQuitFromLAN AppTransitionsOrphanQuitFromListener
  AppLifecycleScenarioTests AppMessagingScenarioTests AppSizeScenarioTests
  AppTransitionsOrphanFromLANBeforeFlush AppTransitionsOrphanFromLANAfterFlush
  AppTransitionsOrphanFromListenerAfterFlush AppTransitionsOrphanFromListenerBeforeFlush
  AppInterfaceSwitchingScenarioTests AppSizeOnlineLAN AppSizeOnlineHub AppSizeOnlineListener
  AppAnnounceRateScenarioTests AppPushSeamEdgeTests AppDialScenarioTests AppSizeAsleep
  AppSizeToReferenceApp AppTransitionRegressionCells
)

suites=()
if [ $# -eq 0 ]; then
  suites=("${all[@]}")
else
  for arg in "$@"; do
    matched=0
    for suite in "${all[@]}"; do
      if [ "$suite" = "$arg" ]; then suites+=("$suite"); matched=1; fi
    done
    if [ $matched -eq 0 ]; then echo "no comprehensive suite is named $arg" >&2; exit 2; fi
  done
fi

mkdir -p "$dir"
developer=$(xcode-select -p)
helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
bundle=$scratch/debug/ReTiCAMsgrCoreTests.xctest/Contents/MacOS/ReTiCAMsgrCoreTests
export DYLD_FRAMEWORK_PATH=$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
export DYLD_LIBRARY_PATH=$developer/Platforms/MacOSX.platform/Developer/usr/lib
if [ ! -x "$bundle" ]; then echo "no test bundle at $bundle: build the tests first" >&2; exit 2; fi

start=$(date +%s)
for suite in "${suites[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$processes" ]; do sleep 2; done
  ( s=$(date +%s)
    "$helper" --test-bundle-path "$bundle" --filter "ReTiCAMsgrCoreTests\.$suite/" "$bundle" --testing-library swift-testing \
       > "$dir/$suite.log" 2>&1
    echo "exit $? wall $(( $(date +%s) - s )) s" >> "$dir/$suite.log" ) &
done
wait
echo "all done in $(( $(date +%s) - start )) s"
for suite in "${suites[@]}"; do
  echo "$suite: $(grep -a -E 'Test run with' "$dir/$suite.log" | tail -1) $(tail -1 "$dir/$suite.log")"
done
