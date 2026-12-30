// N60VirtualDeviceProtocol.h
// E36 S2: the one artefact shared by the app and the Notch Sixty virtual audio driver (a separate repository).
// The driver repository copies this file; keep it free of platform headers so both sides can include it.
// Spec: docs/VIRTUAL_DEVICE_PROTOCOL.md. Programme audio moves through the shared-memory ring in n60/vd_ring.h (E36 G1, transport A).
#ifndef N60_VIRTUAL_DEVICE_PROTOCOL_H
#define N60_VIRTUAL_DEVICE_PROTOCOL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Protocol version this app build speaks. The app accepts only the versions it lists in Swift
/// (`VirtualDeviceProtocol.acceptedVersions`); any other value reads as "unknown driver version".
#define N60_VD_PROTOCOL_VERSION 1u

/// Bundle identifier of the driver's plug-in, looked up with kAudioHardwarePropertyTranslateBundleIDToPlugIn.
#define N60_VD_PLUGIN_BUNDLE_ID "com.dhdook.NotchSixty.VirtualDriver"

/// Device UID of the virtual output device the plug-in publishes while a lease is valid (E36 S5: the app takes over
/// and restores the macOS default output by this UID). The driver (X2) must publish exactly this UID.
#define N60_VD_DEVICE_UID "com.dhdook.NotchSixty.VirtualDriver.Device"

/// Custom property selectors on the plug-in object (scope global, element main). Four-character codes.
/// Wire form: the driver lists all six in kAudioObjectPropertyCustomPropertyInfoList as CFPropertyList with no qualifier
/// (the HAL carries no other custom property), and every value is a CFData holding the raw bytes named below. A read
/// returns a retained CFData; a write passes a CFDataRef the writer keeps.
#define N60_VD_PROP_PROTOCOL_VERSION 0x6e367076u /* 'n6pv' read: uint32 protocol version the driver speaks */
#define N60_VD_PROP_LEASE            0x6e366c73u /* 'n6ls' write: N60VDLease */
#define N60_VD_PROP_CLOCK_SCALAR     0x6e366373u /* 'n6cs' write: float64 rate scalar (S3) */
#define N60_VD_PROP_DAC_RATES        0x6e366472u /* 'n6dr' write: float64[] rates the DAC offers (S3) */
#define N60_VD_PROP_LAYOUT           0x6e366c79u /* 'n6ly' write: uint32 channel layout code (S3) */
#define N60_VD_PROP_LATENCY          0x6e366c74u /* 'n6lt' write: uint32 frames of added delay (S6) */

/// Value encodings (E36 S3, G6): the bytes inside the CFData. All values are native-endian, written whole in one call.
///  CLOCK_SCALAR  float64, the factor the driver multiplies its clock by: 1.0 nominal, always within 1 +- 0.001.
///  DAC_RATES     float64[1 ... N60_VD_MAX_DAC_RATES], ascending, in Hz: the rates the driver offers. While the driver path
///                is on the app writes the DAC's rates up to 384 kHz; pinning to one rate is a one-entry list.
///  LAYOUT        uint32, one of the N60_VD_LAYOUT_* codes below.
#define N60_VD_MAX_DAC_RATES 32u
#define N60_VD_CLOCK_SCALAR_MAX_PPM 1000u

/// Layout codes. The driver offers `N60_VD_LAYOUT_CHANNELS(code)` channels in the ring; its ring channel count is the
/// build constant N60_VD_RING_MAX_CHANNELS (16) in n60/vd_ring.h, so codes only say how many are in use.
#define N60_VD_LAYOUT_STEREO  1u /* 2 channels */
#define N60_VD_LAYOUT_5_1     2u /* 6 */
#define N60_VD_LAYOUT_7_1     3u /* 8 */
#define N60_VD_LAYOUT_5_1_4   4u /* 10 */
#define N60_VD_LAYOUT_7_1_4   5u /* 12 */
/* E36 S15: the codes are in the order they were added, not by channel count, and two counts repeat (8 is 7.1 and 5.1.2),
 * so neither side may pick a layout from a channel count. A driver that predates a code refuses it. */
#define N60_VD_LAYOUT_3_1     6u /* 4 */
#define N60_VD_LAYOUT_5_1_2   7u /* 8 */
#define N60_VD_LAYOUT_9_1_6   8u /* 16 */

/// The app renews the lease this often (control-plane timer, never the audio callback) and the driver removes
/// the device this long after the last renewal.
#define N60_VD_LEASE_RENEW_MS  250u
#define N60_VD_LEASE_EXPIRY_MS 2000u

/* Lease flag (E36 S9): this app sizes its ring cushion for large write blocks, so the driver may publish the device with
 * a zero-timestamp period above Apple's minimum (which lets clients use large buffers). Without it the driver keeps the
 * short period, so an older app keeps playing. Read when the device is published. */
#define N60_VD_LEASE_FLAG_LARGE_PERIOD 0x1u

/// Lease value. `validMs` of 0 releases the lease at once (normal Quit). `sequence` rises by one per write so the
/// driver can ignore a stale or replayed write. `sessionToken` identifies one app run.
typedef struct N60VDLease {
    uint32_t protocolVersion; /* the version the app speaks */
    uint32_t sessionToken;
    uint64_t sequence;
    uint32_t validMs;
    uint32_t flags; /* N60_VD_LEASE_FLAG_*, otherwise zero; a driver before E36 S9 ignores it */
} N60VDLease;

#ifdef __cplusplus
}
#endif

#endif
