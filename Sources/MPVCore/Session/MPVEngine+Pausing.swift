import Foundation

// Pauses playback and reports where it stopped.
package extension MPVSession {

    struct PauseRequest {

        let cancellation: MPVOperationCancellation
        let continuation: CheckedContinuation<Duration?, Never>
    }

    /// Pauses and returns where mpv stopped, read right after the pause on the engine's queue,
    /// so no later report moves it: the frame a scheduled pause ends on (`pause-stop-pts`), the
    /// frame on screen (`video-pts-on-screen`; time-pos runs on between frames), or time-pos
    /// where mpv can't tell. `nil` when no file plays.
    func pauseReadingPosition() async -> Duration? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    continuation.resume(returning: nil)
                    return
                }

                self.setPlayingImmediately(false)
                continuation.resume(returning: self.pausedPosition())
            }
        }
    }

    /// Pauses, waits until playback has stopped, and returns where. `pause` is set at once, but a
    /// scheduled pause plays the frames already queued first. `nil` when no file plays, or when
    /// playback, a seek, another item, or cancellation ends the wait.
    @discardableResult
    func pauseAndWait() async -> Duration? {
        let cancellation = MPVOperationCancellation()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [weak self] in
                    guard let self, !self.isClosed else {
                        continuation.resume(returning: nil)
                        return
                    }

                    // A seek or an end reported before this pause must not end its wait.
                    self.drainEvents()
                    self.setPlayingImmediately(false)

                    guard !cancellation.isCancelled, self.handle != nil, self.isFileLoaded else {
                        continuation.resume(returning: nil)
                        return
                    }

                    self.pauseRequests.append(.init(cancellation: cancellation, continuation: continuation))
                    self.completePausesIfIdle()
                }
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            self?.queue.async { [weak self] in
                self?.cancelPauses { $0.cancellation === cancellation }
            }
        }
    }

    func completePausesIfIdle() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !pauseRequests.isEmpty, getFlag("core-idle") == true else { return }

        completePauses()
    }

    /// Completes the waiting pauses on an idle core. Commands that move playback canceled them
    /// first, so the core stopped for the pause, or for buffering, a restart, or the file's end.
    func completePauses() {
        dispatchPrecondition(condition: .onQueue(queue))

        // Buffering keeps the frames a scheduled pause waits for from playing. A hold applies
        // such a pause now and leaves one that took effect as it is.
        _ = setPropertyImmediately("playback-hold", to: "yes")
        _ = applyDisplaySwitchHold()

        let isRestartingOrEnding = getFlag("seeking") == true || getFlag("playback-abort") == true
        finishPauses(at: isRestartingOrEnding ? nil : pausedPosition() ?? lastPosition)
    }

    func cancelPauses(where isIncluded: (PauseRequest) -> Bool = { _ in true }) {
        dispatchPrecondition(condition: .onQueue(queue))
        finishPauses(at: nil, where: isIncluded)
    }

    private func finishPauses(at position: Duration?, where isIncluded: (PauseRequest) -> Bool = { _ in true }) {
        let finished = pauseRequests.filter(isIncluded)
        pauseRequests.removeAll(where: isIncluded)

        for request in finished {
            request.continuation.resume(returning: position)
        }
    }

    private func pausedPosition() -> Duration? {
        guard handle != nil, isFileLoaded else { return nil }

        return (getDouble("pause-stop-pts") ?? getDouble("video-pts-on-screen") ?? getDouble("time-pos"))
            .flatMap(Duration.init(mpvSeconds:))
    }
}
