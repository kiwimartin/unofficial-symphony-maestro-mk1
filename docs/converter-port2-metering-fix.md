# Converter meters after a 32-to-64 channel change

## Evidence and source revision

Based on the fork's current `main`, `dc80495b29cc5ccd4c0c2cf06d2632da93efdec4`
(app 0.9.33 / 1163, driver 0.11.22 / 153). The original repository's current
`main` is identical. Upstream `dev` at
`94fa8073795ed53c82d8c3a08cd268de9ad7fcff` was also inspected: its intervening
changes do not fix converter meter-bank sizing. The fork has no `dev` branch;
this app-only fix targets its current `main`, without importing later beta or
driver changes. No release or update feed is changed.

The supplied December 5 diagnostic report records a healthy two-port converter
configuration with 32 converter inputs and 64 outputs, with Core Audio advertising
64 channels in each direction. The application nevertheless repeatedly prints
`out=32ch` in `MeterPoll`. Its raw FPGA snapshots contain nonzero peaks in words
118 and 119 (host playback channels 55 and 56: word = 64 + zero-based channel).
For example, one snapshot reports peaks 32 and 30 there while `maxOut` stays at
silence. This identifies a display truncation even though the second-port meter
words are already reaching the application. The log does not prove every
physical signal path works.

## Cause and change

`AppState.startMeterPolling()` sizes the level and peak arrays once, using the
legacy daemon's discovered meter-stream count or the connection identifier's
startup mode. That can still say 32 when converter discovery finishes or the user
selects both ports. Output decoding iterates `outputMeterLevels.count`, and
`smoothMeterLevels` retains the previous array's size. Thus a 64-word playback
snapshot cannot grow a 32-element display. A late input-only growth check did
not cover outputs, peak holds, failed reads, or shrinking a layout.

`resizeConverterMeterBanksIfNeeded()` reconciles both directions' levels and peak
holds with the currently known converter system's independent host counts, at
startup and before each poll reads or decodes a frame. It preserves surviving
entries, initializes added entries to silence, and removes entries no longer in
the layout. It uses the existing converter host maps; it does not invent inputs
from a 64-channel Core Audio format, change the stream format, or alter routing.
Unknown converter layouts, Symphony I/O and USB retain their existing sizing.
The FPGA-read health and stopped-device behavior remain intact. No hardware
write, DriverKit change, IOProc opt-in or extra device query is introduced.

## Verification

`ConverterMeterBankTests` exercise the actual AppState meter loop through an
in-memory `FakeThunderboltDriver` with injected FPGA words:

- A task starts at 32; late discovery exposes output 55/56 and 64 while output 1
  carries a different level. Unsignalled output 33 stays silent.
- Another inventory exposes actual input 32/33/64 and their peak holds.
- Discovery known at startup overrides the connection's stale 32-channel count.
- Different per-direction capacities, empty directions, growth and shrinkage,
  port-selection changes and surviving peak values are covered.
- USB, Symphony I/O and an unresolved layout retain their prior arrays.

The metering source gate had already failed on unmodified main because it still
required the removed `tbAudioRunning &&` expression. It now checks the existing
`CardMeterReadRule` health gate used since 0.9.33. No runtime gate changed.

`.github/workflows/converter-metering-tests.yml` builds the app and runs the
complete Swift package test suite on macOS 26, with logs, xUnit results and the
exact toolchain uploaded as artifacts. The Linux workspace cannot compile the
macOS frameworks; native build/test results are recorded in the pull request.
No installer, signature, release tag or production artifact is produced.

The first native CI build (Xcode 26.6 / Swift 6.3.3) also exposed three
pre-existing compile errors in the synced main: eleven direct children in a
`CommandsBuilder`, ambiguous `withExtendedLifetime` result typing in the existing
deactivation timeout, and an untyped `compactMap` in `MixerStripReviewTests`.
A separate build-fix commit splits Help into a second additive commands modifier
and makes the two closure result types explicit. Menu actions, delegate retention,
the 120-second timeout and driver activation/deactivation policy are unchanged.
These fixes are required to compile and exercise the app-level regression tests.

In CI run 4 all six new regressions passed both alone and in the full suite.
Of 2,442 tests, one existing Core Audio wall-clock check failed under concurrent
HAL load (3.062 seconds versus its two-second bound). The workflow now runs
`rateWaitHonoursDeadline` in its own invocation and the other tests separately;
it retains the original assertion and executes every test. Its log and xUnit
report are separate artifacts. No Core Audio timeout or test bound is changed.

Real hardware validation of this patch: **not run**. The report supplies the
observed input to the regression test, not a successful hardware retest. For
acceptance, run an appropriately signed app build on the affected Mac, select
64 channels, verify `out=64ch`, and send isolated signals to channels 33, 55/56
and 64. Check their meters and peak holds against the selected channels, then
switch to 32 and back to 64 and repeat after a converter power cycle. Verify
inputs only for channels the actual converter layout supports. Do not change
routing, clock settings or macOS security settings merely to test this fix.
