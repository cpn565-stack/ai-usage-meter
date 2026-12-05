# Performance acceptance — v1.3

Baseline: b33078225da405f8a37cda8f90a00c6312da7ac9 (UI v2).
GitHub baseline Build workflow 47529080631 succeeded. This is not a performance measurement.
The implementation environment is Linux, with no AppKit/macOS display, so baseline and final real click-to-visible numbers remain UNMEASURED. Do not merge/release based on this document alone.

Measure on the same M1 Max / 32 GB Mac, Release build and same accounts/fixture:
- Baseline and candidate: warm opens 50, stale opens 50, slow/offline 30 each, cold first opens 30; p50/p95 (nearest rank)/max; no beachballs.
- Warm p95 <= 100 ms (p50 <= 50 ms); stale/slow/offline p95 <= 150 ms; first open p95 <= 250 ms.
- Instruments Time Profiler, Hangs, Points of Interest, Allocations. PopoverOpenAction is action duration, not actual click-to-visible; confirm presentation and responsiveness separately.
- Five minutes idle CPU (<0.5% one-core) and physical footprint (target <=80 MB; compare baseline); 100 open/close and 60-minute endurance.
- High/low screens, Dock, display changes; fixed header/attention/footer, scrolling only when needed.
- Existing debug/release self-tests plus new performance tests. Preserve all credential/security behavior. Never log auth data.
- No automatic tag, release, merge or appcast change.

Record baseline/candidate/raw sample counts and traces; every untested item must remain explicitly unverified.
