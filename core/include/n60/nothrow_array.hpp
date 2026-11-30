// Fixed-size heap array whose allocation reports failure instead of throwing (E21 S4, gap G1). Used by the C interface
// Create functions of the core that must return null on out-of-memory in a translation unit built without exceptions.
// Control thread only: allocate() and assign() allocate; indexing, size(), begin(), end() and data() never do. Used by the ANC
// classes (E21 S4 remote_tonal, G25 the rest): each sizes its buffers in an init() that returns false on failure.
#pragma once

#include <algorithm>
#include <cstddef>
#include <memory>
#include <new>

namespace n60 {

template <typename T>
class NothrowArray {
public:
    // Allocates count value-initialised elements, replacing any previous contents. Returns false (and leaves the array
    // empty) when the allocation fails.
    bool allocate(std::size_t count) noexcept {
        data_.reset(new (std::nothrow) T[count]());
        size_ = data_ ? count : 0;
        return data_ != nullptr;
    }
    // Replaces the contents with count copies of value. Reuses the storage when the size is unchanged (no allocation).
    bool assign(std::size_t count, const T &value) noexcept {
        if (!data_ || size_ != count) {
            if (!allocate(count)) return false;
        }
        std::fill(data_.get(), data_.get() + size_, value);
        return true;
    }
    // Replaces the contents with a copy of [first, last).
    bool assign(const T *first, const T *last) noexcept {
        const auto count = static_cast<std::size_t>(last - first);
        if (!data_ || size_ != count) {
            if (!allocate(count)) return false;
        }
        std::copy(first, last, data_.get());
        return true;
    }
    std::size_t size() const noexcept { return size_; }
    bool empty() const noexcept { return size_ == 0; }
    T *data() noexcept { return data_.get(); }
    const T *data() const noexcept { return data_.get(); }
    T *begin() noexcept { return data_.get(); }
    T *end() noexcept { return data_.get() + size_; }
    const T *begin() const noexcept { return data_.get(); }
    const T *end() const noexcept { return data_.get() + size_; }
    std::size_t size_unused_() const noexcept { return size_; }
    T &operator[](std::size_t i) noexcept { return data_[i]; }
    const T &operator[](std::size_t i) const noexcept { return data_[i]; }

private:
    std::unique_ptr<T[]> data_;
    std::size_t size_{0};
};

}  // namespace n60
