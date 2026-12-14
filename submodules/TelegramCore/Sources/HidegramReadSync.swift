import Foundation
import Postbox
import SwiftSignalKit

// A pending Postbox push alone cannot establish its origin. Only a local inbox
// action can authorize a specific cloud mark, independently of folder opt-in.
enum HidegramReadRoute {
    case telegram, folder, ignore

    static func classify(_ transaction: Transaction, id: MessageId, thread: Int64?) -> HidegramReadRoute {
        guard id.namespace == Namespaces.Message.Cloud, id.id > 0, id.id < Int32.max - 1,
              id.peerId.id._internalGetInt64Value() > 0,
              let peer = transaction.getPeer(id.peerId), peer.id == id.peerId, peerKeepsReadState(peer) else { return .ignore }
        switch id.peerId.namespace {
        case Namespaces.Peer.CloudUser:
            return peer is TelegramUser && thread == nil ? .folder : .ignore
        case Namespaces.Peer.CloudGroup:
            return peer is TelegramGroup && thread == nil ? .folder : .ignore
        case Namespaces.Peer.CloudChannel:
            guard let channel = peer as? TelegramChannel else { return .ignore }
            if channel.flags.contains(.isMonoforum) {
                return thread != nil ? .folder : .ignore
            }
            switch channel.info {
            case .group:
                return .folder
            case .broadcast:
                guard thread == nil, !channel.flags.contains(.isForum), !channel.flags.contains(.isGigagroup),
                      case .personal? = channel.accessHash,
                      transaction.getMessage(id)?.threadId == nil else { return .ignore }
                return .telegram
            }
        default:
            return .ignore
        }
    }

    struct Intent: Codable, Equatable {
        let account: Int64
        let test: Bool
        let through: Int32
    }

    static func key(_ peerId: PeerId) -> ValueBoxKey {
        return ValueBoxKey("Hidegram.BroadcastInbox.v1.\(peerId.toInt64())")
    }

    static func localInbox(_ transaction: Transaction, id: MessageId, explicitTop: Bool = false) {
        switch classify(transaction, id: id, thread: nil) {
        case .telegram:
            guard let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId.namespace == Namespaces.Peer.CloudUser,
                  let read = transaction.getPeerReadStates(id.peerId)?.first(where: { $0.0 == id.namespace })?.1,
                  case let .idBased(mark, _, known, _, false) = read, mark == id.id,
                  transaction.getMessage(id) != nil || (explicitTop && known == id.id),
                  case .Push? = transaction.getIncomingReadStateSynchronizationOperation(id.peerId) else { return }
            let intent = Intent(account: state.peerId.toInt64(), test: state.isTestingEnvironment, through: mark)
            transaction.setPreferencesEntry(key: key(id.peerId), value: PreferencesEntry(intent))
        case .folder:
            HidegramReadSync.capture(transaction, id: id)
        case .ignore:
            break
        }
    }
}

public final class HidegramReadSync {
    public static let consent = """
    Telegram receives and stores broadcast channel read positions. Official clients share those unread counts.

    For groups and direct messages, choose the same private, non-shared iCloud Drive folder on both devices. Only opted-in Hidegram clients use those positions.

    Account, chat, topic, device and read IDs are stored in readable files in iCloud Drive. No message text or Secret Chats. Anyone with folder access can see or change the IDs. Sync checks while active, without guaranteed background updates. Disconnect stops this device and leaves files in iCloud.
    """

    private struct Configuration: Codable {
        var bookmark: Data
        var device: UUID
        var own: [HidegramPosition]
        var received: [HidegramPosition]
    }

    private static let queue = DispatchQueue(label: "Hidegram.ReadPositions", qos: .utility)
    // Confined to queue. Activity belongs to logged-in UI contexts, never extensions.
    private static var sessions: [String: HidegramReadSync] = [:]
    private let key: String
    private var defaultsKey: String { "HidegramReadSync.v1." + key }
    private var config: Configuration?
    private var local = HidegramPositions()
    private var received = HidegramPositions()
    private var contexts: [UUID: Postbox] = [:]
    private var active = Set<UUID>()
    private var timer: DispatchSourceTimer?
    private var status = "Off"
    private var savePending = false
    private var generation = UUID()
    private var applying = false

    private static func code(_ peer: PeerId, _ test: Bool) -> String {
        return (test ? "test-" : "live-") + String(peer.id._internalGetInt64Value())
    }

    private init(key: String) {
        self.key = key
        if let data = UserDefaults.standard.data(forKey: self.defaultsKey) {
            guard data.count <= 655360, let saved = try? JSONDecoder().decode(Configuration.self, from: data) else {
                self.status = "Off · local settings damaged. Choose the folder again."
                return
            }
            self.config = saved
            // Earlier builds also cached broadcasts. Recheck channel scopes before publishing.
            for row in saved.own { self.local.record(row) }
            self.checkSavedScopes = true
            for row in saved.received { self.received.record(row) }
            self.status = "Configured · waiting for an active window"
        }
    }

    private func save() {
        guard var config = self.config else {
            UserDefaults.standard.removeObject(forKey: self.defaultsKey)
            return
        }
        config.own = self.local.rows
        config.received = self.received.rows
        if let data = try? JSONEncoder().encode(config), data.count <= 655360 {
            UserDefaults.standard.set(data, forKey: self.defaultsKey)
        } else {
            self.status = "Could not save locally. Choose the folder again."
        }
    }

    public static func observe(account: Account, foreground: Signal<Bool, NoError>) -> Disposable {
        let key = code(account.peerId, account.testingEnvironment)
        let postbox = account.postbox
        let token = UUID()
        queue.async {
            let session = sessions[key] ?? HidegramReadSync(key: key)
            sessions[key] = session
            session.contexts[token] = postbox
        }
        let disposable = (foreground |> distinctUntilChanged).start(next: { value in
            queue.async {
                guard let session = sessions[key], session.contexts[token] != nil else { return }
                if value { session.active.insert(token) } else { session.active.remove(token) }
                session.updateTimer()
            }
        })
        return ActionDisposable {
            disposable.dispose()
            queue.async {
                guard let session = sessions[key] else { return }
                session.active.remove(token)
                session.contexts.removeValue(forKey: token)
                session.updateTimer()
                if session.contexts.isEmpty {
                    if session.savePending { session.save() }
                    sessions.removeValue(forKey: key)
                }
            }
        }
    }

    public static func inspect(account: Account, completion: @escaping (String, Bool) -> Void) {
        let key = code(account.peerId, account.testingEnvironment)
        queue.async {
            let session = sessions[key]
            let text = session?.status ?? "No active account window"
            let enabled = session?.config != nil
            DispatchQueue.main.async { completion(text, enabled) }
        }
    }

    public static func configure(account: Account, folder: URL?, completion: @escaping (String) -> Void) {
        let key = code(account.peerId, account.testingEnvironment)
        queue.async {
            guard let session = sessions[key] else {
                DispatchQueue.main.async { completion("Reopen the account and try again.") }
                return
            }
            if let folder {
                do {
                    let bookmark = try HidegramFolder.access(folder) {
                        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw HidegramFolder.Failure.unavailable }
                        return try HidegramFolder.bookmark(folder)
                    }
                    // Reauthorizing the same folder keeps unsent reads. Switching folders
                    // requires Disconnect first, so old metadata cannot follow a new choice.
                    if var current = session.config {
                        guard let old = try? HidegramFolder.resolve(current.bookmark), old.standardizedFileURL == folder.standardizedFileURL else {
                            DispatchQueue.main.async { completion("Disconnect before choosing a different or expired folder. Unsent positions will be removed.") }
                            return
                        }
                        current.bookmark = bookmark
                        session.config = current
                    } else {
                        session.config = Configuration(bookmark: bookmark, device: UUID(), own: [], received: [])
                    }
                } catch {
                    DispatchQueue.main.async { completion("Folder unavailable. Choose a writable private folder in iCloud Drive. Settings unchanged.") }
                    return
                }
                session.status = "Configured · waiting for an active window"
            } else {
                session.config = nil
                session.local = HidegramPositions()
                session.received = HidegramPositions()
                session.status = "Off · iCloud files left in place"
            }
            session.generation = UUID()
            session.save()
            session.timer?.cancel()
            session.timer = nil
            session.updateTimer()
            let text = session.status
            DispatchQueue.main.async { completion(text) }
        }
    }

    static func capture(_ transaction: Transaction, id: MessageId, thread: Int64? = nil) {
        guard HidegramReadRoute.classify(transaction, id: id, thread: thread) == .folder,
              let state = transaction.getState() as? AuthorizedAccountState,
              state.peerId.namespace == Namespaces.Peer.CloudUser else { return }
        let scope = HidegramPosition.Scope(namespace: id.peerId.namespace._internalGetInt32Value(), peer: id.peerId.id._internalGetInt64Value(), thread: thread)
        let row = HidegramPosition(scope: scope, through: id.id)
        let key = code(state.peerId, state.isTestingEnvironment)
        transaction.afterCommit {
            queue.async {
                guard let session = sessions[key], session.config != nil, session.local.record(row), !session.savePending else { return }
                session.savePending = true
                // Coalesce the many afterCommit callbacks from a single folder read.
                queue.async { [weak session] in
                    guard let session else { return }
                    session.savePending = false
                    session.save()
                }
            }
        }
    }

    private func updateTimer() {
        guard self.config != nil, !self.active.isEmpty else {
            self.timer?.cancel()
            self.timer = nil
            return
        }
        guard self.timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.schedule(deadline: .now() + 45, repeating: 45, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in self?.refresh() }
        self.timer = timer
        timer.resume()
        self.refresh()
    }

    private var checkSavedScopes = false

    private func refresh() {
        guard let config = self.config, let token = self.active.first, let box = self.contexts[token] else { return }
        if self.checkSavedScopes {
            guard !self.applying else { return }
            self.applying = true
            let saved = self.local.rows
            let generation = self.generation
            let key = self.key
            let _ = box.transaction { transaction -> [HidegramPosition]? in
                guard let state = transaction.getState() as? AuthorizedAccountState,
                      state.peerId.namespace == Namespaces.Peer.CloudUser,
                      HidegramReadSync.code(state.peerId, state.isTestingEnvironment) == key else { return nil }
                return saved.filter { row in
                    let peerId = PeerId(namespace: ._internalFromInt32Value(row.scope.namespace), id: ._internalFromInt64Value(row.scope.peer))
                    let id = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: row.through)
                    return HidegramReadRoute.classify(transaction, id: id, thread: row.scope.thread) == .folder
                }
            }.start(next: { [weak self] allowed in
                HidegramReadSync.queue.async { [weak self] in
                    guard let self else { return }
                    self.applying = false
                    guard generation == self.generation, let allowed else { return }
                    let previous = Set(saved.map { $0.scope })
                    let current = self.local.rows
                    self.local = HidegramPositions()
                    for row in allowed { self.local.record(row) }
                    let kept = Set(allowed.map { $0.scope })
                    for row in current where !previous.contains(row.scope) || kept.contains(row.scope) { self.local.record(row) }
                    self.checkSavedScopes = false
                    self.save()
                    self.refresh()
                }
            })
            return
        }
        let before = self.received.values
        do {
            let root = try HidegramFolder.resolve(config.bookmark)
            let local = HidegramSnapshot(version: 1, account: self.key, device: config.device, rows: self.local.rows)
            let complete = try HidegramFolder.access(root) {
                try HidegramFolder.exchange(root: root, local: local, merged: &self.received)
            }
            self.status = complete ? "On · last folder check succeeded" : "On · some files are unavailable or invalid"
        } catch HidegramFolder.Failure.tooMany {
            self.status = "Paused · folder file limit reached. Disconnect and choose a fresh folder on both devices."
        } catch {
            self.status = "Configured · folder or file unavailable. Retrying while active. Check access or reconnect."
        }
        if before != self.received.values { self.save() }
        // Recheck even unchanged positions. Server dialog refresh can restore an old badge.
        // Only interactive actions enter local, never positions applied from a file.
        guard !self.applying else { return }
        var rows = self.received
        for row in self.local.rows { rows.record(row) }
        self.apply(rows.rows, offset: 0, generation: self.generation)
    }

    private func apply(_ rows: [HidegramPosition], offset: Int, generation: UUID) {
        guard generation == self.generation, offset < rows.count, let token = self.active.first, let postbox = self.contexts[token] else {
            self.applying = false
            return
        }
        self.applying = true
        let end = min(rows.count, offset + 48)
        let key = self.key
        let _ = postbox.transaction { transaction -> Void in
            guard let state = transaction.getState() as? AuthorizedAccountState,
                  state.peerId.namespace == Namespaces.Peer.CloudUser,
                  HidegramReadSync.code(state.peerId, state.isTestingEnvironment) == key else { return }
            for row in rows[offset..<end] { HidegramReadSync.apply(row, transaction: transaction) }
        }.start(completed: { [weak self] in
            HidegramReadSync.queue.async { [weak self] in self?.apply(rows, offset: end, generation: generation) }
        })
    }

    static func apply(_ row: HidegramPosition, transaction: Transaction) {
        guard row.valid else { return }
        let peerId = PeerId(namespace: ._internalFromInt32Value(row.scope.namespace), id: ._internalFromInt64Value(row.scope.peer))
        let cloud = Namespaces.Message.Cloud
        let id = MessageId(peerId: peerId, namespace: cloud, id: row.through)
        guard HidegramReadRoute.classify(transaction, id: id, thread: row.scope.thread) == .folder else { return }
        guard let thread = row.scope.thread else {
            transaction.applyLocalInboxPosition(id)
            return
        }
        guard var data = transaction.getMessageHistoryThreadInfo(peerId: peerId, threadId: thread)?.data.get(MessageHistoryThreadData.self),
              data.maxIncomingReadId >= 0, row.through > data.maxIncomingReadId else { return }
        let top = max(data.maxKnownMessageId, transaction.getMessageHistoryThreadTopMessage(peerId: peerId, threadId: thread, namespaces: [cloud])?.id.id ?? 0)
        guard row.through <= top else { return }
        if row.through == top {
            data.incomingUnreadCount = 0
        } else if data.incomingUnreadCount > 0 {
            let range = (data.maxIncomingReadId + 1)...row.through
            guard transaction.getHoles(peerId: peerId, threadId: thread, namespace: cloud, space: .everywhere, in: range).isEmpty else { return }
            let ids = transaction.messageIdsInRange(peerId: peerId, namespace: cloud, range: range, limit: 513)
            guard ids.count <= 512 else { return }
            for id in ids {
                guard let message = transaction.getMessage(id) else { return }
                if message.threadId == thread && !message.flags.intersection(.IsIncomingMask).isEmpty {
                    data.incomingUnreadCount = max(0, data.incomingUnreadCount - 1)
                }
            }
        }
        data.maxIncomingReadId = row.through
        if let entry = StoredMessageHistoryThreadInfo(data) {
            transaction.setMessageHistoryThreadInfo(peerId: peerId, threadId: thread, info: entry)
        }
    }
}
