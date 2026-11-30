import Foundation
import MediaPlayer
#if os(iOS)
import UIKit
#endif

/// Lock screen / Control Centre / AirPods: press = play/pause, double press (next track) = ask AI while the app is
/// open (nothing when locked — no skipping). Also the "now playing" card.
@MainActor
final class RemoteControls {
    static let shared = RemoteControls()

    var toggle: (() -> Void)?
    var next: (() -> Void)?
    private var registered = false

    func activate() {
        guard !registered else { return }
        registered = true
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.run(self?.toggle) ?? .commandFailed }
        c.pauseCommand.addTarget { [weak self] _ in self?.run(self?.toggle) ?? .commandFailed }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.run(self?.toggle) ?? .commandFailed }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.run(self?.next) ?? .commandFailed }
        for cmd in [c.previousTrackCommand, c.skipForwardCommand, c.skipBackwardCommand, c.seekForwardCommand, c.seekBackwardCommand,
                    c.changePlaybackPositionCommand] { cmd.isEnabled = false }
    }

    private nonisolated func run(_ f: (() -> Void)?) -> MPRemoteCommandHandlerStatus {
        guard let f else { return .noActionableNowPlayingItem }
        DispatchQueue.main.async { f() }
        return .success
    }

    /// The card on the lock screen: chapter · author · book, cover, playing or paused.
    /// `elapsed` / `duration` = this chapter's narration (the lock screen shows it as a hairline; not draggable).
    func nowPlaying(title: String, author: String?, book: String, cover: PlatformImage?, playing: Bool, rate: Double,
                    elapsed: Double? = nil, duration: Double? = nil) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyAlbumTitle: book,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let duration, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(max(0, elapsed ?? 0), duration)
        }
        if let author { info[MPMediaItemPropertyArtist] = author }
        if let cover { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover } }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        #endif
    }

    func clear() {
        toggle = nil; next = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    static var appIsActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }
}
