import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

public struct CachedBlockedPeerIds: Codable, Equatable {
    public var peerIds: [PeerId]

    public init(peerIds: [PeerId]) {
        self.peerIds = peerIds
    }
}

func updateCachedBlockedPeerId(transaction: Transaction, peerId: PeerId, isBlocked: Bool) {
    transaction.updatePreferencesEntry(key: PreferencesKeys.blockedPeerIds, { entry in
        var ids = Set(entry?.get(CachedBlockedPeerIds.self)?.peerIds ?? [])
        let changed: Bool
        if isBlocked {
            changed = ids.insert(peerId).inserted
        } else {
            changed = ids.remove(peerId) != nil
        }
        if !changed && entry != nil {
            return entry
        }
        return PreferencesEntry(CachedBlockedPeerIds(peerIds: Array(ids)))
    })
}

func setCachedBlockedPeerIds(transaction: Transaction, peerIds: Set<PeerId>) {
    transaction.updatePreferencesEntry(key: PreferencesKeys.blockedPeerIds, { entry in
        let existing = Set(entry?.get(CachedBlockedPeerIds.self)?.peerIds ?? [])
        if existing == peerIds && entry != nil {
            return entry
        }
        return PreferencesEntry(CachedBlockedPeerIds(peerIds: Array(peerIds)))
    })
}

func _internal_blockedPeerIds(account: Account) -> Signal<Set<PeerId>, NoError> {
    return account.postbox.preferencesView(keys: [PreferencesKeys.blockedPeerIds])
    |> map { view -> Set<PeerId> in
        if let entry = view.values[PreferencesKeys.blockedPeerIds]?.get(CachedBlockedPeerIds.self) {
            return Set(entry.peerIds)
        } else {
            return Set()
        }
    }
    |> distinctUntilChanged
}

func managedSynchronizeBlockedPeerIds(postbox: Postbox, network: Network) -> Signal<Never, NoError> {
    func fetchPage(offset: Int32, accumulated: Set<PeerId>) -> Signal<Set<PeerId>, NoError> {
        let limit: Int32 = 200
        return network.request(Api.functions.contacts.getBlocked(flags: 0, offset: offset, limit: limit))
        |> retryRequestIfNotFrozen
        |> mapToSignal { result -> Signal<Set<PeerId>, NoError> in
            guard let result else {
                return .single(accumulated)
            }
            let blocked: [Api.PeerBlocked]
            let totalCount: Int
            let isSlice: Bool
            switch result {
            case let .blocked(data):
                blocked = data.blocked
                totalCount = Int(offset) + blocked.count
                isSlice = false
            case let .blockedSlice(data):
                blocked = data.blocked
                totalCount = max(0, Int(data.count))
                isSlice = true
            }
            var updated = accumulated
            for item in blocked {
                switch item {
                case let .peerBlocked(data):
                    updated.insert(data.peerId.peerId)
                }
            }
            let nextOffset = offset + Int32(clamping: blocked.count)
            if isSlice && !blocked.isEmpty && Int(nextOffset) < totalCount {
                return fetchPage(offset: nextOffset, accumulated: updated)
            } else {
                return .single(updated)
            }
        }
    }

    return fetchPage(offset: 0, accumulated: Set())
    |> mapToSignal { peerIds -> Signal<Never, NoError> in
        return postbox.transaction { transaction -> Void in
            setCachedBlockedPeerIds(transaction: transaction, peerIds: peerIds)
        }
        |> ignoreValues
    }
}

func _internal_requestUpdatePeerIsBlocked(account: Account, peerId: PeerId, isBlocked: Bool, sourceMessageId: MessageId? = nil) -> Signal<Void, NoError> {
    return account.postbox.transaction { transaction -> Signal<Void, NoError> in
        if let peer = transaction.getPeer(peerId), let inputPeer = apiInputPeer(peer, sourceMessageId: sourceMessageId, transaction: transaction) {
            let signal: Signal<Api.Bool, MTRpcError>
            if isBlocked {
                signal = account.network.request(Api.functions.contacts.block(flags: 0, id: inputPeer))
            } else {
                signal = account.network.request(Api.functions.contacts.unblock(flags: 0, id: inputPeer))
            }
            return signal
                |> map(Optional.init)
                |> `catch` { _ -> Signal<Api.Bool?, NoError> in
                    return .single(nil)
                }
                |> mapToSignal { result -> Signal<Void, NoError> in
                    return account.postbox.transaction { transaction -> Void in
                        if result != nil {
                            transaction.updatePeerCachedData(peerIds: Set([peerId]), update: { _, current in
                                let previous: CachedUserData
                                if let current = current as? CachedUserData {
                                    previous = current
                                } else {
                                    previous = CachedUserData()
                                }
                                return previous.withUpdatedIsBlocked(isBlocked)
                            })
                            updateCachedBlockedPeerId(transaction: transaction, peerId: peerId, isBlocked: isBlocked)
                        }
                    }
                }
        } else {
            return .complete()
        }
    } |> switchToLatest
}

func _internal_requestUpdatePeerIsBlockedFromStories(account: Account, peerId: PeerId, isBlocked: Bool) -> Signal<Void, NoError> {
    return account.postbox.transaction { transaction -> Signal<Void, NoError> in
        if let peer = transaction.getPeer(peerId), let inputPeer = apiInputPeer(peer) {
            let flags: Int32 = 1 << 0
            let signal: Signal<Api.Bool, MTRpcError>
            if isBlocked {
                signal = account.network.request(Api.functions.contacts.block(flags: flags, id: inputPeer))
            } else {
                signal = account.network.request(Api.functions.contacts.unblock(flags: flags, id: inputPeer))
            }
            return signal
                |> map(Optional.init)
                |> `catch` { _ -> Signal<Api.Bool?, NoError> in
                    return .single(nil)
                }
                |> mapToSignal { result -> Signal<Void, NoError> in
                    return account.postbox.transaction { transaction -> Void in
                        if result != nil {
                            transaction.updatePeerCachedData(peerIds: Set([peerId]), update: { _, current in
                                let previous: CachedUserData
                                if let current = current as? CachedUserData {
                                    previous = current
                                } else {
                                    previous = CachedUserData()
                                }
                                var userFlags = previous.flags
                                if isBlocked {
                                    userFlags.insert(.isBlockedFromStories)
                                } else {
                                    userFlags.remove(.isBlockedFromStories)
                                }
                                return previous.withUpdatedFlags(userFlags)
                            })
                        }
                    }
                }
        } else {
            return .complete()
        }
    } |> switchToLatest
}
