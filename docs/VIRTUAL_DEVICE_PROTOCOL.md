# Virtual device protocol (E36 S2)

Between the Notch Sixty app and its optional virtual audio driver (separate private repository, E36). Header:
`NotchSixty/Audio/VirtualDevice/N60VirtualDeviceProtocol.h`; the driver repository copies it. App side:
`NotchSixty/Audio/VirtualDevice/VirtualDeviceDriver.swift`. Written from Apple's AudioServerPlugIn and Audio Object
documentation; no third-party code.

## Scope

The properties below are control only. Programme audio moves through a shared-memory ring (transport A, E36 G1 closed
23 Nov 2026): see "Programme ring". Nothing in the property protocol runs on an audio thread; the sandboxed app uses only
public property calls (no mach-lookup exception).

## Discovery

The app finds the plug-in object with `kAudioHardwarePropertyTranslateBundleIDToPlugIn` and the bundle ID
`N60_VD_PLUGIN_BUNDLE_ID`. No plug-in object means "not installed". The app never installs, loads, removes or
restarts anything.

## Properties

All are custom properties on the plug-in object, scope global, element main. Selectors are four-character codes.

| Selector | Code | Direction | Value | Slice |
| --- | --- | --- | --- | --- |
| `N60_VD_PROP_PROTOCOL_VERSION` | `n6pv` | read | uint32 version the driver speaks | S2 |
| `N60_VD_PROP_LEASE` | `n6ls` | write | `N60VDLease` | S2 |
| `N60_VD_PROP_CLOCK_SCALAR` | `n6cs` | write | float64 rate scalar | S3 |
| `N60_VD_PROP_DAC_RATES` | `n6dr` | write | float64 array, the DAC's rates up to 384 kHz | S3 |
| `N60_VD_PROP_LAYOUT` | `n6ly` | write | uint32 layout code (stereo to 9.1.6) | S3 |
| `N60_VD_PROP_LATENCY` | `n6lt` | write | uint32 frames of added delay | S6 |

### Wire form

The HAL carries a plug-in's custom property only when the object describes it in
`kAudioObjectPropertyCustomPropertyInfoList`, and only as a CFString or CFPropertyList (`AudioServerPlugIn.h`).
Otherwise a client's read fails with `'who?'`, which the app reports as unknown version 0. The driver lists all six
selectors as `kAudioServerPlugInCustomPropertyDataTypeCFPropertyList` with no qualifier, and every value is a CFData
holding the raw bytes below. A read returns a retained CFData the reader releases; a write passes a CFDataRef the writer
keeps. A wrong reference size, a null or non-CFData value and a wrong byte length are refused. The protocol version
stays 1: the raw form never reached a client, so there is no installed base to tell apart.

### Value encodings (S3)

The bytes inside the CFData. Native-endian, one property call per value; `N60VirtualDeviceProtocol.h` has the macros.

- `n6cs` clock scalar: float64, the factor the driver multiplies its clock by. 1.0 nominal, always within 1 +- 0.001
  (`N60_VD_CLOCK_SCALAR_MAX_PPM`). The app writes it every 250 ms with the lease while the driver path is on.
- `n6dr` DAC rates: float64 array, 1 to 32 entries, ascending, Hz. The rates the driver offers; the app writes the DAC's
  rates up to 384 kHz, and a one-entry list pins the device to one rate. The driver keeps its current rate while that
  rate is in the list and otherwise moves to the nearest one, so a longer list does not move it: the app always writes the
  DAC's rate alone first, and leaves the longer list only while automatic rate following is on. The ring header's rate is
  restarted by the driver at StartIO; the app plays a ring at another rate than the DAC's as silence.
- `n6ly` layout: uint32 code, `N60_VD_LAYOUT_STEREO` (1, 2 channels), `_5_1` (2, 6), `_7_1` (3, 8), `_5_1_4` (4, 10),
  `_7_1_4` (5, 12), `_3_1` (6, 4), `_5_1_2` (7, 8), `_9_1_6` (8, 16). Codes are in the order they were added, and 7.1 and
  5.1.2 both have 8 channels, so neither side picks a layout by channel count; a change between them is a device
  configuration change. Codes 6 to 8 came with E36 S15 and X4 without a protocol version bump: an older driver refuses
  them (`kAudioHardwareIllegalOperationError`) and the app says the driver needs an update for that layout.
- Ring channel order, as the driver writes it (driver repository `core/include/n60vd/channel_order.hpp`, X2; checked by `testAppLabelsMatchTheDriversChannelOrderTable`). Core Audio channel labels by ring index: stereo 1, 2 (L, R); 5.1 adds 3, 4, 5, 6 (C, LFE, Ls, Rs); 7.1 adds 33, 34 (Lrs, Rrs); 5.1.4 is 5.1 then 13, 15, 52, 54 (Ltf, Rtf, Ltr, Rtr); 7.1.4 is 7.1 then 13, 15, 52, 54; 3.1 is 1, 2, 3, 4 (L, R, C, LFE); 5.1.2 is 5.1 then 49, 51 (Ltm, Rtm); 9.1.6 is 7.1 then 35, 36 (Lw, Rw), 13, 15 (Ltf, Rtf), 49, 51 (Ltm, Rtm), 52, 54 (Ltr, Rtr). Earlier wording (S3b, the driver must write it): L, R, C, LFE, Ls, Rs, then 7.1 adds Lrs, Rrs; 5.1.4 adds Ltf, Rtf, Ltr, Rtr after Rs; 7.1.4 is 7.1 then Ltf, Rtf, Ltr, Rtr. The app labels the ring's channels in this order (`VirtualDeviceLayout.channelLabels`).
- Shared memory: POSIX shm name `<TeamID>.group.n60vd/n60vd` (app-group entitlement `$(TeamIdentifierPrefix)group.n60vd`; the app reads its own entitlement for the id).
- `n6lt` latency (S6a): uint32 frames of added delay.

## Programme ring (S3)

Header `core/include/n60/vd_ring.h` (copied into the driver repository). The driver creates a POSIX shared-memory object
and writes interleaved float32 frames; the app maps it read-only and reads it from the DAC's callback. There is no input
stream, so macOS shows neither the orange nor the purple capture indicator and asks for no microphone permission.

- Name: `<app group id>/n60vd`, at most 31 characters in all (macOS shared-memory limit). The app group id is
  `<TeamID>.group.n60vd` (22 characters). The app needs only the app-group entitlement; no mach-lookup exception (the
  Mach handshake, A1, needs one and is not used).
- The driver writes the ring header when it publishes the device, as well as at each IO start: the app maps the ring as
  soon as its lease is accepted, which can be before any client has played into the device.
- Size is fixed at 8 MiB (`N60_VD_RING_BYTES`): 384 kHz with 12 channels holds 0.45 s.
- Header, 4096 bytes, then the frames. The writer is the only writer of `writeFrames` (release); a restart bumps `epoch`.
  The reader holds its prime level after each read (at least 1024 frames), starts and resumes at prime plus one read,
  drops back to that if the ring runs half full, and re-primes after running dry.
- Write blocks (vd ring ABI v4, E36 S9): the writer stores each block's frame count in `writeBlockFrames` (header offset
  28, formerly zero; layout version unchanged). The reader raises its prime level to one read plus one block when that is
  more, never lowering it until the writer restarts, and steers to the level in force. A raise does not stop playback: if
  what is queued is too little, the reader runs dry once and re-primes to the new level. A driver before S9 leaves 0 and the
  base level holds. A reader before S9 ignores the field.
- The driver must not advertise an input stream and must not become the default input device: the stub probe's input
  stream made macOS choose it as the default input. The device is output only.
- The app steers the driver's clock with the scalar above so the fill stays at the target; no resampling.

## Version gate

The app lists the versions it speaks (`VirtualDeviceProtocol.acceptedVersions`). A driver below
`minimumVersion` is "needs update"; a version the app does not list (usually newer) is "unknown version"; a plug-in
that does not answer the version read is "unknown version 0". Both are refused: the driver path is never used and
nothing falls back to the process tap silently (E36 design note 7).

## Lease

The app writes `N60VDLease` every `N60_VD_LEASE_RENEW_MS` (250 ms) from a control-plane timer. The driver publishes its
device only while a lease is valid and removes it `N60_VD_LEASE_EXPIRY_MS` (2 s) after the last write, so a crash or
force-quit leaves macOS on a real output. `sequence` rises by one per write (the driver ignores an older one);
`sessionToken` identifies one app run; `validMs` 0 releases at once.
`flags` (E36 S9, formerly reserved zero): `N60_VD_LEASE_FLAG_LARGE_PERIOD` says the app sizes its cushion for large write
blocks. The driver reads it when it publishes the device and then reports a zero-timestamp period of 12288 frames (Apple's
`AudioServerPlugIn.h` minimum is 10923); without it the period stays 1024, so an older app keeps playing as before. An
older driver ignores the flag. Normal Quit writes the release after the system
output is restored (S5). If the first write fails the app starts no timer and reports "lease refused".

## Status model

`not installed`, `installed (version)`, `needs update`, `unknown version`, `in use` (this run holds the lease) and
`lease refused`. S4 renders them; S5 acts on them.

## System output (S5)

The virtual output device's UID is `N60_VD_DEVICE_UID`. When the user switches to the driver path the app stores the
current default output's UID (persisted, key `e36.previousOutputUID`), makes the virtual device the macOS default
output, then holds the lease. Switching back, or a normal Quit, restores the stored UID first and releases the lease
after. After a crash the next launch restores the stored UID if the default output is still the virtual device (or
unreadable) and always clears the record; if macOS already moved the default to a real output, that choice stands. The selected DAC stays authoritative; the app never selects the
virtual device as its own output (S3).
