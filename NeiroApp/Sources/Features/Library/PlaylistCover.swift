import SwiftUI

/// 空列表复用 1024px App 图标；有作品时使用服务端最新作品信息。
struct PlaylistCover: View {
    let playlist: PlaylistSummary
    var cornerRadius: CGFloat = 10
    var originRoute: APIOriginRoute? = nil
    @Environment(\.asmrAPI) private var api

    private var coverURL: URL? {
        guard playlist.worksCount != 0 else { return nil }
        if playlist.coverType == "custom", let api {
            return api.playlistCustomCoverURL(id: playlist.id, version: playlist.coverVersion, originRoute: originRoute)
        }
        if let id = playlist.latestWorkID, id > 0 {
            return api?.coverURL(workId: id, type: "main", originRoute: originRoute)
        }
        return api?.playlistCoverURL(from: playlist.mainCoverUrl, originRoute: originRoute)
    }

    var body: some View {
        Group {
            if let coverURL {
                if let originRoute {
                    RemoteImage(url: coverURL, contentMode: .fill, targetPointSize: CGSize(width: 210, height: 210))
                        .environment(\.sourceRequestContext, originRoute.sourceRequestContext)
                } else {
                    RemoteImage(url: coverURL, contentMode: .fill, targetPointSize: CGSize(width: 210, height: 210))
                }
            } else {
                Image("NeiroLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }
}
