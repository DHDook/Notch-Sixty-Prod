#ifndef N60_NULLABILITY_H
#define N60_NULLABILITY_H

/* Clang nullability qualifiers, empty on other compilers (g++, MSVC). */
#if defined(__clang__)
#define N60_NONNULL _Nonnull
#define N60_NULLABLE _Nullable
#else
#define N60_NONNULL
#define N60_NULLABLE
#endif

/* A function defined in a header: static inline in C, inline in C++ (one definition across units). */
#ifdef __cplusplus
#define N60_HEADER_INLINE inline
#else
#define N60_HEADER_INLINE static inline
#endif

#endif
