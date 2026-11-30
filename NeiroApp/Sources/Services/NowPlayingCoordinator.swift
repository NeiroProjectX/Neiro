import Foundation
import MediaPlayer
import UIKit

/// 负责系统锁屏与控制中心 NowPlaying 元数据、伪装封套与进度分发。
@MainActor
final class NowPlayingCoordinator {
    static let shared = NowPlayingCoordinator()

    private init() {}

    /// 默认伪装封面：使用软件图标或深色底板。
    static let defaultDisguisedLockScreenArtwork: UIImage = {
        if let logo = UIImage(named: "NeiroLogo") {
            return logo
        }
        let size = CGSize(width: 600, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(red: 27/255, green: 26/255, blue: 30/255, alpha: 1.0).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }()

    static var disguisedLockScreenArtwork: UIImage { defaultDisguisedLockScreenArtwork }

    var effectiveDisguiseArtwork: UIImage {
        DisguiseCoverStore.loadCustomCover() ?? Self.defaultDisguisedLockScreenArtwork
    }

    var effectiveDisguiseTitle: String {
        let custom = UserDefaults.standard.string(forKey: "neiro.privacy.disguiseTitle")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? NeiroLocalization.string("音频播放") : custom
    }

    var effectiveDisguiseArtist: String {
        let custom = UserDefaults.standard.string(forKey: "neiro.privacy.disguiseArtist")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? "Neiro" : custom
    }

    var effectiveDisguiseAlbum: String {
        UserDefaults.standard.string(forKey: "neiro.privacy.disguiseAlbum")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 分发完整 NowPlaying 元数据（曲目、封面、时长、播放速率、进度）。
    func publish(track: AudioTrack?,
                 duration: Double,
                 isPlaying: Bool,
                 speed: Float,
                 elapsedTime: Double,
                 isDisguised: Bool,
                 artworkImage: UIImage?,
                 session: AudioNowPlayingSession?) {
        guard let center = session?.session.nowPlayingInfoCenter else { return }
        guard let track else {
            center.nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info = center.nowPlayingInfo ?? [:]
        if isDisguised {
            info[MPMediaItemPropertyTitle] = effectiveDisguiseTitle
            info[MPMediaItemPropertyArtist] = effectiveDisguiseArtist
            info[MPMediaItemPropertyAlbumTitle] = effectiveDisguiseAlbum
            let image = artworkImage ?? effectiveDisguiseArtwork
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        } else {
            info[MPMediaItemPropertyTitle] = track.title
            if let mount = track.sourceMount {
                info[MPMediaItemPropertyArtist] = ExternalSourceID.displayName(for: "\(mount.providerID)|\(mount.instanceID)")
            } else {
                info[MPMediaItemPropertyArtist] = track.artist ?? ""
            }
            info[MPMediaItemPropertyAlbumTitle] = track.album ?? ""
            if let artworkImage {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in artworkImage }
            } else {
                info[MPMediaItemPropertyArtwork] = nil
            }
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: isPlaying ? Double(speed) : 0.0)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedTime

        center.nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 仅更新播放速率与时间进度，不触碰已加载的封面或标题。
    func publishProgress(elapsedTime: Double,
                         isPlaying: Bool,
                         speed: Float,
                         session: AudioNowPlayingSession?) {
        guard let center = session?.session.nowPlayingInfoCenter else { return }
        var info = center.nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: isPlaying ? Double(speed) : 0.0)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedTime
        center.nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 发布已就绪的封面图片。
    func publishArtwork(image: UIImage, session: AudioNowPlayingSession?) {
        guard let center = session?.session.nowPlayingInfoCenter else { return }
        var info = center.nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        center.nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
