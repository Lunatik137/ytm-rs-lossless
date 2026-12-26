struct PlaybackRecovery {
    struct Attempt {
        let preferredSource: AudioSourceId
        var excludedSources: Set<AudioSourceId> = []
    }

    private var attempts = 0
    private var failedSources = Set<AudioSourceId>()

    mutating func next(after failedSource: AudioSourceId, pinnedSource: AudioSourceId,
                       youtubeOnly: Bool) -> Attempt? {
        let canSwitch = pinnedSource == .AUTO && !(youtubeOnly && failedSource == .YOUTUBE)
        failedSources.insert(failedSource)
        if attempts == 0, (failedSource != .MYSPOTI && failedSource != .NCT) || !canSwitch {
            attempts += 1
            return Attempt(preferredSource: failedSource)
        }
        guard canSwitch, attempts < 2 else { return nil }
        attempts = 2
        return Attempt(preferredSource: .AUTO, excludedSources: failedSources)
    }
}
