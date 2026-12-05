# v1.3 performance implementation — independent acceptance

Baseline: b33078225da405f8a37cda8f90a00c6312da7ac9 (UI v2).
Branch: perf/popover-optimization. PR #6. No automatic merge/release/tag/appcast update.

## Reproduce locally
Use separate worktrees so your current source and installed app are not overwritten.
```sh
git fetch origin
git worktree add --detach ../usage-meter-baseline b330782
git worktree add --detach ../usage-meter-perf origin/perf/popover-optimization
cd ../usage-meter-perf
test -f Sources/UsageMeter/Secrets.swift || cp Secrets.example.swift Sources/UsageMeter/Secrets.swift
swift build
swift run UsageMeter --self-test
swift build -c release
swift run -c release UsageMeter --self-test
swift run -c release UsageMeter --self-test-performance
```
The self-tests use a separate preference suite and injected offline inputs.
Use local Secrets.swift only for an authorized live-account smoke test; never commit it.
Build CI and tests are prerequisites, not evidence of real-device latency.

## Independent review
Use the original v1.3 spec T01–T34, including rollback and security requirements. Inspect commits by stage. Verify stable slot/bucket identity, no hidden render, no synchronous discovery on the click path, same visible behavior and no token/security regressions. Test both typed and untyped failures, disable/re-enable races, keychain opt-in, stale/slow/offline, quick close/reopen, screen geometry, and palette thresholds.
New offline tests cover representative cases, not all real-world scenarios. Pay particular attention to partial/empty discovery authority, actual schema migrations, elapsed/countdown freshness, D2, actual screen placement, and wake/backoff. The fixed-control extreme-small-screen fallback deliberately prioritizes controls and needs physical verification.

## Real-device acceptance (not yet measured)
Run baseline and candidate release binaries on the same M1 Max/32 GB Mac; don't run two production instances with real credentials simultaneously.
Use Instruments Time Profiler, Hangs, Points of Interest and Allocations; action-duration signposts do NOT establish click-to-visible.
Record 50 warm, 50 stale, 30 slow/offline each, 30 fresh-start samples; p50/p95/max, actual first visible/interactive frame, beachballs. Warm p95 <=100ms, p50 <=50ms; slow/stale/offline p95 <=150ms, first open p95 <=250ms.
Set USAGEMETER_PERF=1 for optional counters. Signposts: PopoverOpenAction, PopoverWillAppear, PopoverDidAppear, PanelRender, PanelLayout, SettingsRender, Discovery, NetworkRequest, ProviderRefresh, RefreshRound.
Compare idle CPU for five minutes (<0.5% single core), physical footprint (suggested <=80MB or explain variance), 100 open/close cycles and one-hour endurance. Verify high/low display, Dock and external display; no unnecessary scrolling if content fits. Compare screenshots to UI v2. Test light/dark/system, increased contrast, warning/critical glow and pace tick, VoiceOver, attention jump and shortcuts.
Record all results, remaining gaps, exact SHA and raw samples. No real-device metrics have been collected in this Linux environment. Do not merge or publish until independently accepted.
