// E21 S12 part 8: one spelling of an atomic struct member for headers shared by C and C++.
// C++ (core) sees std::atomic<T>; C (the bridges, harnesses, Swift's clang importer) sees C11 _Atomic. Both are
// lock-free and layout-compatible for the integer and bool members used here (clang, gcc, clang-cl).
#ifndef N60_C_ATOMIC_H
#define N60_C_ATOMIC_H
#ifdef __cplusplus
#include <atomic>
#define N60_ATOMIC(T) std::atomic<T>
#define N60_ATOMIC_LOAD_ACQUIRE(p) ((p)->load(std::memory_order_acquire))
#else
#include <stdatomic.h>
#define N60_ATOMIC(T) _Atomic T
#define N60_ATOMIC_LOAD_ACQUIRE(p) atomic_load_explicit((p), memory_order_acquire)
#endif
#endif
