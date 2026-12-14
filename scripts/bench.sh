#!/bin/zsh
# Usage: scripts/bench.sh [--prepare | --only R1 | --only R4K] [--skip-build]
set -euo pipefail
cd "${0:A:h:h}"
references=(R1 R4K)
build=1
prepare=0
while (( $# )); do
    case "$1" in
        --only)
            (( $# >= 2 )) && [[ "$2" == R1 || "$2" == R4K ]] || { echo 'Expected --only R1 or --only R4K' >&2; exit 2; }
            references=("$2")
            shift ;;
        --prepare) prepare=1 ;;
        --skip-build) build=0 ;;
        -h|--help) sed -n '2p' "$0"; exit 0 ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
    shift
done

cache="$PWD/Benchmarks/cache"
mkdir -p "$cache" Benchmarks/results
# Multiple copies of the script in this worktree must not regenerate or measure at the same time.
zmodload zsh/system
zsystem flock -t 0 -f bench_lock "$0" || { echo "A Kinema benchmark is already running." >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/kinema-bench.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export KINEMA_REFERENCE_CACHE="$cache"
# Conformed sound and thumbnails for the reference media: kept beside it, out of the person's own cache.
export KINEMA_CACHE_DIR="$cache/media-cache"
export KINEMA_BENCH_SWIFT="$(swift --version | sed -n '1p')"
export KINEMA_BENCH_OS="$(sw_vers -productVersion)"
export KINEMA_BENCH_SHA="$(git rev-parse HEAD 2>/dev/null || echo source)"
export KINEMA_BENCH_BRANCH="$(git branch --show-current 2>/dev/null || true)"
export KINEMA_BENCH_DIRTY="$(git status --porcelain --untracked-files=no 2>/dev/null || true)"
flags=(-c release -j 3 -Xswiftc -enable-testing)
if (( build )); then
    swift build "${flags[@]}" --build-tests
fi
run() {
    local scenario=$1
    echo "Benchmark $scenario"
    KINEMA_REFERENCE_MODE="$scenario" KINEMA_REFERENCE_OUTPUT="$work/$scenario.json" \
        timeout 1500 swift test "${flags[@]}" --skip-build --filter RealFootageBenchmark
}
if (( prepare )) || [[ ! -f "$cache/v1-r1-a.mov" || ! -f "$cache/v1-r1-b.mov" || ! -f "$cache/v1-r1-c.mov" ||
                       ! -f "$cache/v1-r4k-main10.mov" || ! -f "$cache/v1-r4k-avc.mov" ]]; then
    run prepare
fi
(( prepare )) && exit 0
export KINEMA_BENCH_LOAD="$(sysctl -n vm.loadavg 2>/dev/null || true)"
export KINEMA_BENCH_POWER="$(pmset -g ps 2>/dev/null | sed -n '1p' || true)"
export KINEMA_BENCH_OTHER="$(pgrep -fil 'swift-frontend|swiftpm-testing-helper|xctest' 2>/dev/null | wc -l | tr -d ' ' || true)"
for scenario in "${references[@]}"; do
    scenario_status=0
    run "$scenario" || scenario_status=$?
    print -r -- "$scenario_status" >"$work/$scenario.status"
done
/usr/bin/python3 scripts/bench-report.py "$work" "${references[@]}"
