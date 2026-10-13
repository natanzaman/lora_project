#!/usr/bin/env bash
# Single gate for MeshKit: run from anywhere, exit 0 only if every step passes.
#
#   tools/check.sh                    # everything, swift test 3 times
#   CHECK_TEST_RUNS=6 tools/check.sh  # more test runs (flakiness)
#   CHECK_SKIP_IOS=1 tools/check.sh   # skip the iOS Simulator build
#   tools/check.sh --quick [TestFilter...]  # iteration loop, NOT the commit gate: one swift test
#                                     # run (only the filters given, else everything but the soak
#                                     # sweep), no iOS build; ends with QUICK CHECKS PASSED
#
# Steps: Swift build with zero warnings (library, CLI and tests, -warnings-as-errors),
# swift test N times (the soak sweep only in the first), iOS Simulator library build with zero warnings in Sources/,
# demo app: reproducible xcodegen output and an iOS Simulator build with zero warnings in Sources/ and App/,
# Python vector checker and unit tests, field report tests (stdlib python3), secret scan of tracked files, and
# festy_app untouched. Logs go to .build-check/logs/.
set -u -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SCRATCH="$ROOT/.build-check"
LOGS="$SCRATCH/logs"
DERIVED="$ROOT/.build-xcode"
PY="$ROOT/tools/ref_python/.venv/bin/python"
FESTY_APP="${FESTY_APP:-/Users/natanzamanzadeh/festy_app}"
RUNS="${CHECK_TEST_RUNS:-3}"
mkdir -p "$LOGS"

results=()
failed=0
pass() { results+=("PASS  $1"); echo "==> PASS  $1"; }
fail() { results+=("FAIL  $1"); echo "==> FAIL  $1"; failed=1; }
step() { echo; echo "==> $1"; }

# Quick mode: same build, the same warnings rule and the same tail checks, but one test run
# (the filters given, else everything but the soak sweep) and no iOS build. It never replaces the
# full gate: the last run before a commit is `tools/check.sh` on the tree being committed.
if [ "${1:-}" = "--quick" ]; then
    shift
    filters=()
    for f in "$@"; do filters+=(--filter "$f"); done

    step "quick: swift build (library, meshctl, tests) with -warnings-as-errors"
    if swift build --build-tests --scratch-path "$SCRATCH" -Xswiftc -warnings-as-errors \
            >"$LOGS/quick-build.log" 2>&1; then
        warnings=$(grep -E "warning:" "$LOGS/quick-build.log" | grep -v "/checkouts/" | sort -u | wc -l | tr -d ' ')
        if [ "$warnings" = "0" ]; then pass "swift build, 0 warnings"
        else grep -E "warning:" "$LOGS/quick-build.log" | grep -v "/checkouts/" | sort -u; fail "swift build: $warnings warning(s)"; fi
    else
        grep -E "error:|warning:" "$LOGS/quick-build.log" | sort -u | head -40
        fail "swift build (see $LOGS/quick-build.log)"
    fi

    if [ ${#filters[@]} -gt 0 ]; then scope="${filters[*]}"; sel=("${filters[@]}")
    else scope="all but IntegrationSoakSweepTests"; sel=(--skip IntegrationSoakSweepTests); fi
    step "quick: swift test x1 ($scope)"
    log="$LOGS/quick-test.log"
    if swift test --scratch-path "$SCRATCH" -Xswiftc -warnings-as-errors "${sel[@]}" >"$log" 2>&1; then
        summary=$(grep -E "Executed [0-9]+ tests" "$log" | tail -1 | sed 's/^[[:space:]]*//')
        echo "    $summary"
        if grep -qE "(with|and) 0 failures" <<<"$summary" && ! grep -qE "Executed 0 tests" <<<"$summary"; then pass "swift test x1 ($scope)"
        else fail "swift test: no tests ran or a failure (see $log)"; fi
    else
        grep -E "error:|failed" "$log" | head -20
        fail "swift test (see $log)"
    fi

    results+=("SKIP  iOS Simulator build (--quick)")

    step "quick: Python vector checker and unit tests"
    if [ ! -x "$PY" ]; then
        fail "Python venv missing at $PY"
    else
        if "$PY" tools/ref_python/check_vectors.py >"$LOGS/quick-vectors.log" 2>&1; then
            pass "Python vectors: $(tail -1 "$LOGS/quick-vectors.log")"
        else
            grep -E "FAIL" "$LOGS/quick-vectors.log" | head -20
            fail "Python vectors (see $LOGS/quick-vectors.log)"
        fi
        if (cd tools/ref_python && "$PY" -m unittest discover -s tests -t .) >"$LOGS/quick-pytest.log" 2>&1; then
            pass "Python unit tests: $(grep -E '^Ran ' "$LOGS/quick-pytest.log")"
        else
            tail -20 "$LOGS/quick-pytest.log"
            fail "Python unit tests (see $LOGS/quick-pytest.log)"
        fi
    fi

    step "quick: field report tests"
    if (cd tools && python3 -m unittest field_report_test) >"$LOGS/quick-field-report.log" 2>&1; then
        pass "field report tests: $(grep -E '^Ran ' "$LOGS/quick-field-report.log")"
    else
        tail -20 "$LOGS/quick-field-report.log"
        fail "field report tests (see $LOGS/quick-field-report.log)"
    fi

    step "quick: secret scan of tracked files"
    if python3 tools/check_secrets.py --self-test && python3 tools/check_secrets.py; then pass "secret scan"
    else fail "secret scan"; fi

    step "quick: festy_app untouched"
    if [ ! -d "$FESTY_APP/.git" ]; then
        results+=("SKIP  festy_app not found at $FESTY_APP")
    elif [ -z "$(git -C "$FESTY_APP" status --porcelain)" ]; then
        pass "festy_app git status clean"
    else
        git -C "$FESTY_APP" status --short | head -20
        fail "festy_app has changes"
    fi

    echo
    echo "==== check.sh --quick summary ===="
    printf '%s\n' "${results[@]}"
    if [ "$failed" = "0" ]; then echo "QUICK CHECKS PASSED (not the commit gate)"; else echo "QUICK CHECKS FAILED"; fi
    exit "$failed"
fi

# 1. Build everything with warnings as errors. Because a file with a warning never
# produces an object, an incremental build cannot hide an old warning.
step "swift build (library, meshctl, tests) with -warnings-as-errors"
if swift build --build-tests --scratch-path "$SCRATCH" -Xswiftc -warnings-as-errors \
        >"$LOGS/build.log" 2>&1; then
    warnings=$(grep -E "warning:" "$LOGS/build.log" | grep -v "/checkouts/" | sort -u | wc -l | tr -d ' ')
    if [ "$warnings" = "0" ]; then pass "swift build, 0 warnings"
    else grep -E "warning:" "$LOGS/build.log" | grep -v "/checkouts/" | sort -u; fail "swift build: $warnings warning(s)"; fi
else
    grep -E "error:|warning:" "$LOGS/build.log" | sort -u | head -40
    fail "swift build (see $LOGS/build.log)"
fi

# 2. Tests, several runs to catch flakiness. The 200-seed soak sweep is already a
# statistical test over many runs, so only run 1 includes it.
SWEEP="IntegrationSoakSweepTests"
step "swift test x$RUNS ($SWEEP in run 1 only)"
test_ok=1
for i in $(seq 1 "$RUNS"); do
    log="$LOGS/test-$i.log"
    skip=()
    if [ "$i" != "1" ]; then skip=(--skip "$SWEEP"); fi
    if swift test --scratch-path "$SCRATCH" -Xswiftc -warnings-as-errors ${skip[@]+"${skip[@]}"} >"$log" 2>&1; then
        summary=$(grep -E "Executed [0-9]+ tests" "$log" | tail -1 | sed 's/^[[:space:]]*//')
        echo "    run $i: $summary"
        if ! grep -qE "(with|and) 0 failures" <<<"$summary"; then test_ok=0; fi
        if [ "$i" = "1" ] && ! grep -qE "Test Suite '$SWEEP' passed" "$log"; then
            echo "    run 1: $SWEEP did not run"
            test_ok=0
        fi
    else
        echo "    run $i: FAILED"
        grep -E "error:|failed" "$log" | head -20
        test_ok=0
    fi
done
if [ "$test_ok" = "1" ]; then pass "swift test x$RUNS"; else fail "swift test (see $LOGS/test-*.log)"; fi

# 3. iOS Simulator library build.
if [ "${CHECK_SKIP_IOS:-0}" = "1" ]; then
    results+=("SKIP  iOS Simulator build (CHECK_SKIP_IOS=1)")
else
    step "xcodebuild MeshKit for iOS Simulator"
    if xcodebuild -scheme MeshKit -destination 'generic/platform=iOS Simulator' \
            -derivedDataPath "$DERIVED" build >"$LOGS/ios.log" 2>&1 \
            && grep -q "BUILD SUCCEEDED" "$LOGS/ios.log"; then
        ios_warnings=$(grep -E "^$ROOT/Sources/.*warning:" "$LOGS/ios.log" | sort -u | wc -l | tr -d ' ')
        if [ "$ios_warnings" = "0" ]; then pass "iOS Simulator build, 0 warnings in Sources/"
        else grep -E "^$ROOT/Sources/.*warning:" "$LOGS/ios.log" | sort -u; fail "iOS Simulator build: $ios_warnings warning(s)"; fi
    else
        grep -E "error:" "$LOGS/ios.log" | sort -u | head -20
        fail "iOS Simulator build (see $LOGS/ios.log)"
    fi
fi

# 3b. Demo app (Phase 3): the XcodeGen output must be reproducible (two runs, same project and
# Info.plist), and the app target must build for the iOS Simulator with zero warnings in Sources/ and App/.
if [ "${CHECK_SKIP_IOS:-0}" = "1" ]; then
    results+=("SKIP  demo app build (CHECK_SKIP_IOS=1)")
elif [ ! -f "$ROOT/project.yml" ]; then
    results+=("SKIP  demo app build (no project.yml)")
else
    step "xcodegen reproducible, then xcodebuild MeshKitDemo for iOS Simulator"
    app_sum() { shasum "$ROOT/MeshKitDemo.xcodeproj/project.pbxproj" "$ROOT/App/Info.plist" 2>/dev/null | awk '{print $1}' | tr '\n' ' '; }
    if ! command -v xcodegen >/dev/null 2>&1; then
        fail "demo app: xcodegen not installed"
    elif ! xcodegen generate >"$LOGS/xcodegen-1.log" 2>&1; then
        fail "xcodegen generate (see $LOGS/xcodegen-1.log)"
    else
        first="$(app_sum)"
        if ! xcodegen generate >"$LOGS/xcodegen-2.log" 2>&1 || [ "$first" != "$(app_sum)" ]; then
            fail "xcodegen output is not reproducible (see $LOGS/xcodegen-*.log)"
        else
            pass "xcodegen output reproducible"
            if xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo \
                    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
                    CODE_SIGNING_ALLOWED=NO build >"$LOGS/app.log" 2>&1 \
                    && grep -q "BUILD SUCCEEDED" "$LOGS/app.log"; then
                app_warnings=$(grep -E "^$ROOT/(Sources|App)/.*warning:" "$LOGS/app.log" | sort -u | wc -l | tr -d ' ')
                if [ "$app_warnings" = "0" ]; then pass "demo app iOS Simulator build, 0 warnings in Sources/ and App/"
                else grep -E "^$ROOT/(Sources|App)/.*warning:" "$LOGS/app.log" | sort -u; fail "demo app build: $app_warnings warning(s)"; fi
            else
                grep -E "error:" "$LOGS/app.log" | sort -u | head -20
                fail "demo app iOS Simulator build (see $LOGS/app.log)"
            fi
        fi
    fi
fi

# 4. Python reference: shared vectors and unit tests.
step "Python vector checker"
if [ ! -x "$PY" ]; then
    fail "Python venv missing at $PY"
else
    if "$PY" tools/ref_python/check_vectors.py >"$LOGS/vectors.log" 2>&1; then
        pass "Python vectors: $(tail -1 "$LOGS/vectors.log")"
    else
        grep -E "FAIL" "$LOGS/vectors.log" | head -20
        fail "Python vectors (see $LOGS/vectors.log)"
    fi
    step "Python unit tests"
    if (cd tools/ref_python && "$PY" -m unittest discover -s tests -t .) >"$LOGS/pytest.log" 2>&1; then
        pass "Python unit tests: $(grep -E '^Ran ' "$LOGS/pytest.log")"
    else
        tail -20 "$LOGS/pytest.log"
        fail "Python unit tests (see $LOGS/pytest.log)"
    fi
fi

# 4b. tools/field_report.py (Phase 4 field tests): stdlib python3, not the reference venv (P4-4).
step "field report tests"
if (cd tools && python3 -m unittest field_report_test) >"$LOGS/field-report.log" 2>&1; then
    pass "field report tests: $(grep -E '^Ran ' "$LOGS/field-report.log")"
else
    tail -20 "$LOGS/field-report.log"
    fail "field report tests (see $LOGS/field-report.log)"
fi

# 5. Secrets: crew keys, channel PSKs, BLE PINs in tracked files.
step "secret scan of tracked files"
if python3 tools/check_secrets.py --self-test && python3 tools/check_secrets.py; then
    pass "secret scan"
else
    fail "secret scan"
fi

# 6. festy_app must stay untouched by this project.
step "festy_app untouched"
if [ ! -d "$FESTY_APP/.git" ]; then
    results+=("SKIP  festy_app not found at $FESTY_APP")
elif [ -z "$(git -C "$FESTY_APP" status --porcelain)" ]; then
    pass "festy_app git status clean"
else
    git -C "$FESTY_APP" status --short | head -20
    fail "festy_app has changes"
fi

echo
echo "==== check.sh summary ===="
printf '%s\n' "${results[@]}"
if [ "$failed" = "0" ]; then echo "ALL CHECKS PASSED"; else echo "CHECKS FAILED"; fi
exit "$failed"
