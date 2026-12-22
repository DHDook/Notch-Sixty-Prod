#include "N60PropertyListener.h"

OSStatus N60PropertyListenerAdd(
    AudioObjectID object, const AudioObjectPropertyAddress *address, dispatch_queue_t queue, const void *block)
{
    return AudioObjectAddPropertyListenerBlock(object, address, queue, (AudioObjectPropertyListenerBlock)block);
}

OSStatus N60PropertyListenerRemove(
    AudioObjectID object, const AudioObjectPropertyAddress *address, dispatch_queue_t queue, const void *block)
{
    return AudioObjectRemovePropertyListenerBlock(object, address, queue, (AudioObjectPropertyListenerBlock)block);
}
