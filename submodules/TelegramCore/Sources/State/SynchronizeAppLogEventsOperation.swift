import Foundation
import Postbox
import SwiftSignalKit
import MtProtoKit

func appLogEventSize(_ operation: SynchronizeAppLogEventsOperation) -> Int? {
    return (try? JSONEncoder().encode(operation))?.count
}

func trimAppLogEvents(transaction: Transaction, owner: AnyObject, now: Double) {
    AppLogEventCollection.sync {
        let peerId = PeerId(0)
        let tag = OperationLogTags.SynchronizeAppLogEvents
        var retained: [(Int32, Int)] = []
        var removed: [Int32] = []
        var bytes = 0
        transaction.operationLogEnumerateEntries(peerId: peerId, tag: tag) { entry in
            guard let operation = entry.contents as? SynchronizeAppLogEventsOperation,
                  AppLogEventCollection.allows(owner: owner, identifier: operation.collectionId),
                  let size = appLogEventSize(operation) else {
                removed.append(entry.tagLocalIndex)
                return true
            }
            if case let .add(time, _, _, _) = operation.content,
               !AppLogEventLimits.accepts(time: time, now: now, bytes: size) {
                removed.append(entry.tagLocalIndex)
                return true
            }
            retained.append((entry.tagLocalIndex, size))
            bytes += size
            return true
        }
        var offset = 0
        while retained.count - offset > AppLogEventLimits.queueCount || bytes > AppLogEventLimits.queueBytes {
            removed.append(retained[offset].0)
            bytes -= retained[offset].1
            offset += 1
        }
        for index in removed {
            let _ = transaction.operationLogRemoveEntry(peerId: peerId, tag: tag, tagLocalIndex: index)
        }
    }
}

func purgeInvalidAppLogEvents(postbox: Postbox) -> Signal<Void, NoError> {
    return postbox.transaction { transaction in
        trimAppLogEvents(transaction: transaction, owner: postbox, now: Date().timeIntervalSince1970)
    }
}

func makeAppLogEventContext(postbox: Postbox) -> AppLogEventContext {
    return AppLogEventCollection.makeContext(owner: postbox, purge: { [weak postbox] in
        guard let postbox = postbox else { return }
        let _ = purgeInvalidAppLogEvents(postbox: postbox).start()
    })
}

func _internal_addAppLogEvent(postbox: Postbox, time: Double = Date().timeIntervalSince1970, type: String, peerId: PeerId? = nil, data: JSON = .dictionary([:]), context: AppLogEventContext? = nil) {
}

func _internal_addAppLogEvent(transaction: Transaction, time: Double, type: String, data: JSON) {
}

public func invokeAppLogEventsSynchronization(postbox: Postbox) {
}
