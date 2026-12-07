// E20 S2: realtime function attributes.
//
// N60_RT_NONBLOCKING marks a function that the audio thread calls: it must not allocate, lock, or call anything
// that can. Where the compiler supports clang function effects it is [[clang::nonblocking]], and
// -Wfunction-effects (an error in the core build) rejects a body that calls an unannotated external function.
// Elsewhere it expands to nothing. Place it after the parameter list: `void f(int) N60_RT_NONBLOCKING;`. It includes noexcept, which clang requires with the attribute.
#pragma once

#if defined(__clang__) && defined(__has_cpp_attribute)
#if __has_cpp_attribute(clang::nonblocking)
#define N60_RT_NONBLOCKING noexcept [[clang::nonblocking]]
#endif
#endif
#ifndef N60_RT_NONBLOCKING
#define N60_RT_NONBLOCKING
#endif

// Marks a call the compiler cannot verify but the design guarantees is realtime-safe (a host callback documented to
// obey the realtime rules, a clock read, a C entry point in another translation unit). Every use names its reason.
#if defined(__clang__)
#define N60_RT_TRUST_BEGIN _Pragma("clang diagnostic push") _Pragma("clang diagnostic ignored \"-Wfunction-effects\"")
#define N60_RT_TRUST_END _Pragma("clang diagnostic pop")
#else
#define N60_RT_TRUST_BEGIN
#define N60_RT_TRUST_END
#endif

// Under RealtimeSanitizer (-fsanitize=realtime, the nightly core-rtsan job) a nonblocking function is a realtime context
// at run time, and the sanitizer stops on any intercepted call it lists as unsafe. N60_RT_SANITIZER_PAUSE / _RESUME
// bracket one such call that the design trusts (inside N60_RT_TRUST_BEGIN / _END, naming its reason) so the checks
// resume straight after it. They expand to nothing in every other build, the app included.
#if defined(__has_feature)
#if __has_feature(realtime_sanitizer)
#include <sanitizer/rtsan_interface.h>
#define N60_RT_SANITIZER_PAUSE() __rtsan_disable()
#define N60_RT_SANITIZER_RESUME() __rtsan_enable()
#endif
#endif
#ifndef N60_RT_SANITIZER_PAUSE
#define N60_RT_SANITIZER_PAUSE() ((void)0)
#define N60_RT_SANITIZER_RESUME() ((void)0)
#endif
