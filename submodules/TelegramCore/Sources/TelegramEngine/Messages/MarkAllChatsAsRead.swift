import Foundation
internal import TelegramApi
import Postbox
import SwiftSignalKit
import MtProtoKit


func _internal_markAllChatsAsRead(postbox: Postbox, network: Network, stateManager: AccountStateManager) -> Signal<Void, NoError> {
    return .complete()
}
