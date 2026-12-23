// Per-band loudness contour slopes, dB of shelf per phon away from the reference (E6 S12c). Shared by the LOUDNESS stage and
// the headroom its boost needs (measure/seat_level.cpp), so the two cannot drift. Constants only. kFlatContourDb is the
// master volume at which the System Volume source applies no contour (E30 S5).
#pragma once

namespace n60::contour {
constexpr float kLowDbPerPhon = 0.25f;
constexpr float kHighDbPerPhon = 0.125f;
constexpr float kLowCutDbPerPhon = 0.15f;
constexpr float kHighCutDbPerPhon = 0.075f;
constexpr float kFlatContourDb = -6.0f;
}  // namespace n60::contour
