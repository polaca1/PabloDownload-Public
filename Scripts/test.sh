#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"
W="$(cd "$W" && pwd -P)"
trap 'if [[ -n "${PID:-}" ]]; then kill "$PID" 2>/dev/null || true; fi; rm -rf "$W"' EXIT
cd "$ROOT"
python3 Tests/range_fixture.py "$W/port" >"$W/http.log" 2>&1 & PID=$!
for i in {1..100}; do [[ -s "$W/port" ]] && break; sleep .05; done
PORT="$(cat "$W/port")"
mkdir -p "$W/archive"
python3 Tests/archive_fixture.py "$W/archive"
compile(){ xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O "$@"; }
core=(App/LocalDownloadManager.swift App/DownloadPolicies.swift App/DownloadModel.swift)
PIDS=()
for t in LocalSmoke RecoveryQueueSmoke ProgressSmoke FinalizationSmoke PolicySmoke; do compile "${core[@]}" "Tests/$t.swift" -o "$W/$t" & PIDS+=($!); done
for t in ArchiveSmoke ArchiveCancellationSmoke; do compile App/ArchiveExtractor.swift App/DownloadModel.swift "Tests/$t.swift" -o "$W/$t" & PIDS+=($!); done
for job in "${PIDS[@]}"; do wait "$job"; done
"$W/PolicySmoke"
"$W/LocalSmoke" "$W/local" "$PORT"
"$W/RecoveryQueueSmoke" "$W/recovery"
"$W/ProgressSmoke" "$W/progress" "$PORT"
"$W/ArchiveSmoke" "$W/archive"
"$W/ArchiveCancellationSmoke" "$W/archive"
for phase in crash-stage crash-ready crash-promoted; do
 "$W/FinalizationSmoke" "$W/$phase" "$phase"
 "$W/FinalizationSmoke" "$W/$phase" "${phase/crash/recover}"
done
