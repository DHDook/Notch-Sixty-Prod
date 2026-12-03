// E21 S12 part 8: per-frame kernels stay inline in their headers (the core and the Xcode project use no LTO, so an
// out-of-TU call would cost every frame at up to 384 kHz). `static inline` in C, `inline` in C++ (inside extern "C" the
// name stays unmangled and usable from the C bridges; every TU gets its own copy, merged by the linker).
#ifndef N60_C_INLINE_H
#define N60_C_INLINE_H
#ifdef __cplusplus
#define N60_INLINE inline
#else
#define N60_INLINE static inline
#endif
#endif
