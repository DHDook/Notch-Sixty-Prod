#ifndef N60_PROPERTY_LISTENER_H
#define N60_PROPERTY_LISTENER_H

#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

/* E40 S3 (G6): adds and removes one block object as an audio property listener.
 *
 * Core Audio matches a listener to remove by the block's address. Swift wraps a closure in a new block for every call to
 * AudioObjectAdd/RemovePropertyListenerBlock, so a removal from Swift never matches: it returns noErr and the listener
 * keeps firing. These take the block as a pointer, which Swift passes unchanged.
 *
 * `block` is an AudioObjectPropertyListenerBlock on the heap. Core Audio retains it from the add to the matching removal.
 * Control plane only: never call these from an audio callback. */
OSStatus N60PropertyListenerAdd(
    AudioObjectID object,
    const AudioObjectPropertyAddress * _Nonnull address,
    dispatch_queue_t _Nullable queue,
    const void * _Nonnull block);

OSStatus N60PropertyListenerRemove(
    AudioObjectID object,
    const AudioObjectPropertyAddress * _Nonnull address,
    dispatch_queue_t _Nullable queue,
    const void * _Nonnull block);

#ifdef __cplusplus
}
#endif

#endif
