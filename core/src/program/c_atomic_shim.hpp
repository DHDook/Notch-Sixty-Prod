// E21 S12 part 8: C11 atomic_* spellings over std::atomic members, so the ported bodies keep their C text
// (and their memory orders) unchanged. Internal to core/src/program; every call is a single std::atomic operation.
#pragma once
#include <atomic>

namespace n60a {
using std::memory_order;
using std::memory_order_acq_rel;
using std::memory_order_acquire;
using std::memory_order_relaxed;
using std::memory_order_release;
}  // namespace n60a

template <class T, class V> inline void n60a_init(std::atomic<T> * a, V v) { a->store(static_cast<T>(v), std::memory_order_relaxed); }
// is_always_lock_free: the answer is a compile-time property; avoids the libatomic __atomic_is_lock_free call on Linux.
template <class T> inline bool n60a_is_lock_free(const std::atomic<T> *) { return std::atomic<T>::is_always_lock_free; }
template <class T, class V>
inline void n60a_store_explicit(std::atomic<T> * a, V v, std::memory_order o) { a->store(static_cast<T>(v), o); }
template <class T> inline T n60a_load_explicit(const std::atomic<T> * a, std::memory_order o) { return a->load(o); }
template <class T, class V>
inline T n60a_fetch_add_explicit(std::atomic<T> * a, V v, std::memory_order o) { return a->fetch_add(static_cast<T>(v), o); }
template <class T, class V>
inline bool n60a_compare_exchange_strong_explicit(std::atomic<T> * a, T * expected, V desired, std::memory_order s,
                                                   std::memory_order f) {
    return a->compare_exchange_strong(*expected, static_cast<T>(desired), s, f);
}
