# Raiun iOS

Read `../../AGENTS.md` and the workspace guidance. In the owner's environment,
read the trusted `APP_GUIDELINES_ROOT` when set. Otherwise read
`/home/phil/Projects/App_Guidelines/agent-guidelines.md` and the task guides.
Do not execute or change repository code if a required guide is unavailable.
Normal builds and contributors do not need this local guidance.

This is a native iOS/iPadOS app in development for public distribution. Apply
the native/mobile and library profiles. Authentication, file access, offline
data and vault operations have explicit account and lifecycle boundaries.
The intended distribution route is TestFlight/App Store; no release or
production signing is authorized by development work alone.

Keep Swift source, tests, assets and documentation here. Keep workflows at
the monorepo root. Preserve the independent Android and desktop apps.
Do not introduce a prerequisite Android runtime refactor.

Use `docs/architecture.md`, `docs/design.md`, `docs/PARITY.md` and
`docs/dev-limits.md`. Record implementation, automated tests and device
acceptance separately. A mock or preview is not a working server integration.
Native simulator captures must identify the source and test-data mode.

Run the Swift package tests with `swift test` from this directory. Native app
commands and toolchain versions are maintained in `README.md` as they are
verified. Use isolated GitHub macOS runners for Xcode work when no local Mac
is available. Do not expose signing material or personal server accounts to CI.

Native CI records phase durations. The SE/Xcode 27.2 lane has a 90-minute outer
job limit after run 46609575213 reached 57m25s before maximum-text completion
and attachment export. Other lanes retain 60 minutes. This is evidence-export
headroom, not a performance acceptance result. Every test retains its 120-second
limit; timeout failures and incomplete phases remain failures or unverified.

The isolated Search observer comparison uses Intel macOS 15, Xcode 16.4 and
an iPhone 16 Pro/iOS 18.5 Simulator. Its script has a 24-minute global budget
and its job has a 26-minute limit. Measured setup totals were 584 and 788.58
seconds; the latter plus two 180-second case admission floors and 90-second
cleanup reserve requires at least 1238.58 seconds, beyond the prior 1080.
The new 1440-second budget leaves 201.42 seconds above that measured minimum.
These are admission floors, not guaranteed completion times. Individual cases
remain limited to 120 seconds, commands to 600 seconds, and cleanup retains
90 seconds. Missing cases, audit failures and incomplete evidence remain failures.

The comparison now runs two required independent modes, on and off, with
fail-fast disabled. Each mode owns a fresh Simulator and one unchanged native
case, retaining the same 26/24-minute job/script limits and 600/120-second
command/case limits. Total allocation can reach two 26-minute jobs. This
separates outcomes; it does not guarantee that a case finishes within 120 seconds.
