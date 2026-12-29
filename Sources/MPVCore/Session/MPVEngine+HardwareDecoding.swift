package extension MPVSession {

    /// Where mpv has read the picture up to. Later pictures are decoded from now on.
    private var videoReadPosition: Double {
        let position = withNode("demuxer-cache-state") { MPVDemuxCache.videoReadPosition(in: $0) } ?? nil
        return position ?? lastPosition.seconds
    }

    /// iOS takes VideoToolbox's sessions from an app in the background. mpv then decodes the rest of
    /// the file in software, since it can't know that the system allows a new session again.
    ///
    /// A file goes back to hardware when the app returns, if it was in hardware before or if it was
    /// loading in the background, where it couldn't be.
    func setInBackground(_ isInBackground: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            self.isInBackground = isInBackground
            if isInBackground, !self.hasPlaybackStarted {
                // A file that still loads opens its decoder in the background.
                self.canDecodeInHardware = true
            }
            self.hardwareReturn = !isInBackground && self.canDecodeInHardware ? self.videoReadPosition : nil
            self.returnToHardwareIfReady()
        }
    }

    /// A change of `hwdec` makes a new decoder and seeks exactly to the picture on screen.
    ///
    /// The sound goes back with it, so a playing film waits until its picture moves again and is
    /// where the sound is. A pause is always a good moment.
    internal func returnToHardwareIfReady(pictureMoved: Bool = false) {
        guard let readPosition = hardwareReturn,
              isFileLoaded,
              hasPlaybackStarted,
              !didReachEnd,
              lastSeekable,
              !isSeeking,
              seeks.inFlight == nil,
              seeks.queued == nil,
              pauseRequests.isEmpty
        else { return }

        if !isPaused {
            guard pictureMoved else {
                // A seek may have gone back.
                hardwareReturn = videoReadPosition
                return
            }
            guard playbackDiagnostics.decoder.selectedDecoder == "no" else {
                // A picture that was read after the return shows that the decoder is alive.
                if lastPosition.seconds > readPosition {
                    hardwareReturn = nil
                }
                return
            }
        }

        guard let decoding = getString("hwdec"), decoding != "no" else { return }

        hardwareReturn = nil

        // mpv ignores a value that it already has. A last "no" stands for software, which follows the
        // other decoders anyway. Setting "no" and then the old value would be two changes, and the second
        // gets no seek while the one of the first still runs.
        let sameDecoding = decoding.hasSuffix(",no") ? String(decoding.dropLast(3)) : decoding + ",no"
        let status = setPropertyImmediately("hwdec", to: sameDecoding)

        if status < 0 {
            publishCommandError(status, context: "Return to hardware decoding")
        }
    }
}
