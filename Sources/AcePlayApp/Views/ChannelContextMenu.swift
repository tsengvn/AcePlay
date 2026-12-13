import AceCore
import SwiftUI

extension View {
    func channelContextMenu(
        for channel: ChannelRecord,
        coordinator: PlayerCoordinator,
        onDeleteRecent: @escaping () -> Void
    ) -> some View {
        contextMenu {
            Button {
                coordinator.toggleFavorite(channel: channel)
            } label: {
                Text(
                    channel.isFavorite
                        ? coordinator.tr("Remove from Favorites", "Bỏ khỏi Yêu thích")
                        : coordinator.tr("Add to Favorites", "Thêm vào Yêu thích")
                )
            }

            if !channel.isFavorite {
                Button(role: .destructive, action: onDeleteRecent) {
                    Text(coordinator.tr("Remove from Recents", "Xoá khỏi Gần đây"))
                }
            }
        }
    }
}
