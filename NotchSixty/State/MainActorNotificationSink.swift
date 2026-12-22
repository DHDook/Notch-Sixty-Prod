import Combine
import Foundation

/// E40 S3: notification sinks for main-actor owners.
///
/// Combine calls a notification sink on the posting thread. A closure formed in main-actor code is checked on entry once
/// `DynamicActorIsolation` is on, so one posted from elsewhere would trap. The closure given to Combine here is
/// `@Sendable` (unchecked on entry) and brings the work to the main actor itself.
extension NotificationCenter {
    /// Runs `work` on the main actor for each `name`. A post on the main thread (all of AppKit's) runs it before the post
    /// returns, which quitting relies on; a post from another thread runs it on the next main-queue turn.
    nonisolated func mainActorSink(
        for name: Notification.Name, _ work: @escaping @MainActor @Sendable () -> Void
    ) -> AnyCancellable {
        publisher(for: name).sink { @Sendable _ in
            if Thread.isMainThread {
                // Sound: the main thread is the main actor's executor.
                MainActor.assumeIsolated { work() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
            }
        }
    }
}
