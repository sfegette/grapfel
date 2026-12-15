import Foundation

// MARK: - Retention mode

enum RetentionMode: String, CaseIterable, Identifiable, Codable {
    case sessionOnly = "session-only"
    case lastNTurns  = "last-n-turns"
    case unlimited   = "unlimited"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sessionOnly: return "Session only (no disk)"
        case .lastNTurns:  return "Last \(ConversationStore.maxTurns) turns"
        case .unlimited:   return "Unlimited (capped at \(ConversationStore.maxMessages) messages)"
        }
    }
}

// MARK: - Conversation record

struct ConversationRecord: Codable, Identifiable {
    var id: UUID
    var name: String
    var messages: [ChatMessage]
    var updatedAt: Date

    init(name: String = "New conversation", messages: [ChatMessage] = []) {
        self.id = UUID()
        self.name = name
        self.messages = messages
        self.updatedAt = Date()
    }
}

@Observable
@MainActor
final class ConversationStore {
    static let shared = ConversationStore()

    /// Hard cap on messages stored per conversation (~2 000 tokens × 200 = generous but bounded).
    nonisolated static let maxMessages = 200
    /// Turn-pairs retained under `.lastNTurns` mode (1 turn = 1 user + 1 assistant message).
    nonisolated static let maxTurns = 50
    nonisolated static let persistenceFailureMessage = "Couldn’t save this conversation. It remains open for this session, but your latest changes may be missing after you quit."

    nonisolated static let purgeFailureMessage = "Couldn’t delete some saved conversations. They may still be on this Mac."

    /// Matches what is on disk (in session-only mode, what is in memory).
    private(set) var conversations: [ConversationRecord] = []
    /// Newer versions of conversations whose last save failed, kept for this session.
    private(set) var unsaved: [UUID: ConversationRecord] = [:]
    private(set) var activeID: UUID?
    var persistenceErrorMessage: String?
    /// Separate from save failures so that a later successful save cannot clear it.
    var purgeErrorMessage: String?

    private let directory: URL
    private let userDefaults: UserDefaults
    private let replaceItemAt: (URL, URL) throws -> URL?
    private let setTemporaryFilePermissions: (URL) throws -> Void

    var active: ConversationRecord? {
        activeID.flatMap(record(for:))
    }

    /// The latest version of a conversation, including changes that could not be saved.
    func record(for id: UUID) -> ConversationRecord? {
        unsaved[id] ?? conversations.first { $0.id == id }
    }

    /// All conversations as the user last saw them, for display and export.
    var sessionConversations: [ConversationRecord] {
        let savedIDs = Set(conversations.map(\.id))
        // A conversation whose first save failed (e.g. a legacy import) exists only in `unsaved`.
        let unsavedOnly = unsaved.values.filter { !savedIDs.contains($0.id) }
        return (conversations.map { unsaved[$0.id] ?? $0 } + unsavedOnly)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    private var currentRetentionMode: RetentionMode {
        let rawValue = userDefaults.string(forKey: UserDefaultsKey.retentionMode) ?? RetentionMode.unlimited.rawValue
        return RetentionMode(rawValue: rawValue) ?? .unlimited
    }

    init(
        directory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        replaceItemAt: @escaping (URL, URL) throws -> URL? = { destination, replacement in
            try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
        },
        setTemporaryFilePermissions: @escaping (URL) throws -> Void = { url in
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    ) {
        self.userDefaults = userDefaults
        self.replaceItemAt = replaceItemAt
        self.setTemporaryFilePermissions = setTemporaryFilePermissions
        if let dir = directory {
            self.directory = dir
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("grapfel", isDirectory: true)
            self.directory = support.appendingPathComponent("grapfel/conversations", isDirectory: true)
        }
        try? FileManager.default.createDirectory(
            at: self.directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if currentRetentionMode == .sessionOnly {
            purgeStoredConversations()
        } else {
            migrateIfNeeded()
            loadAll()
        }
        if activeID == nil {
            createAndActivate()
        }
    }

    // MARK: - Actions

    func activate(_ id: UUID) {
        activeID = id
    }

    /// Returns false when the record could not be written.
    @discardableResult
    func save(_ record: ConversationRecord) -> Bool {
        var bounded = record
        bounded.messages = applyRetentionLimit(to: bounded.messages)
        let url = fileURL(for: bounded.id)
        if currentRetentionMode == .sessionOnly {
            try? FileManager.default.removeItem(at: url)
            markSaved(bounded)
            return true
        }

        let tempURL = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        do {
            let data = try encoder().encode(bounded)
            // Write to a temp path, apply permissions, then atomically replace the target.
            // This prevents a brief world-readable window at the final path.
            try data.write(to: tempURL)
            // Permissions are best-effort because a successful write/replacement still leaves
            // the record consistent; failing them must not suppress the memory update.
            try? setTemporaryFilePermissions(tempURL)
            _ = try replaceItemAt(url, tempURL)
            markSaved(bounded)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            unsaved[bounded.id] = bounded
            persistenceErrorMessage = Self.persistenceFailureMessage
            return false
        }
    }

    private func markSaved(_ record: ConversationRecord) {
        upsertInMemoryRecord(record)
        unsaved[record.id] = nil
        // The warning stays while any other conversation is still unsaved.
        if unsaved.isEmpty {
            persistenceErrorMessage = nil
        }
    }

    private func upsertInMemoryRecord(_ record: ConversationRecord) {
        if let idx = conversations.firstIndex(where: { $0.id == record.id }) {
            conversations[idx] = record
        } else {
            conversations.append(record)
        }
        conversations.sort { $0.updatedAt > $1.updatedAt }
    }

    func createAndActivate() {
        let record = ConversationRecord()
        save(record)
        // A failed save must not leave activeID pointing at no record. An empty new
        // conversation has no on-disk state to diverge from, so keep it for this session.
        if !conversations.contains(where: { $0.id == record.id }) {
            upsertInMemoryRecord(record)
        }
        activeID = record.id
    }

    func delete(_ record: ConversationRecord) {
        try? FileManager.default.removeItem(at: fileURL(for: record.id))
        conversations.removeAll { $0.id == record.id }
        unsaved[record.id] = nil
        if activeID == record.id {
            if let first = sessionConversations.first {
                activeID = first.id
            } else {
                createAndActivate()
            }
        }
    }

    func rename(_ id: UUID, to name: String) {
        guard var record = record(for: id) else { return }
        record.name = name
        save(record)
    }

    func applyRetentionMode() {
        switch currentRetentionMode {
        case .sessionOnly:
            let activeConversation = active
            purgeStoredConversations()
            // Memory is now the only copy, so nothing is pending a save.
            unsaved = [:]
            persistenceErrorMessage = nil
            if let activeConversation {
                conversations = [activeConversation]
                activeID = activeConversation.id
            } else {
                conversations = []
                activeID = nil
            }
        case .lastNTurns, .unlimited:
            // Re-save in place: a record whose save fails must stay in memory, which may
            // be its only copy when leaving session-only mode.
            for record in sessionConversations {
                save(record)
            }
        }

        if activeID == nil {
            createAndActivate()
        }
    }

    func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    // MARK: - Persistence

    private func loadAll() {
        guard currentRetentionMode != .sessionOnly else {
            conversations = []
            activeID = nil
            return
        }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        let dec = decoder()
        conversations = files
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> ConversationRecord? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                guard var record = try? dec.decode(ConversationRecord.self, from: data) else { return nil }
                record.messages = applyRetentionLimit(to: record.messages)
                return record
            }
            .sorted { $0.updatedAt > $1.updatedAt }
        activeID = conversations.first?.id
    }

    // Migrate the pre-sidebar single conversation.json into the new directory.
    private func migrateIfNeeded() {
        guard currentRetentionMode != .sessionOnly else {
            try? FileManager.default.removeItem(at: legacyConversationFileURL())
            return
        }

        let oldURL = legacyConversationFileURL()
        // A file that cannot be read or decoded may still hold history, so leave it in place.
        guard let data = try? Data(contentsOf: oldURL),
              let messages = try? JSONDecoder().decode([ChatMessage].self, from: data)
        else { return }
        guard !messages.isEmpty else {
            try? FileManager.default.removeItem(at: oldURL)
            return
        }
        let firstName = messages.first(where: { $0.role == .user })
            .map { ConversationTitleFormatter.title(for: $0.content) }
            ?? "Imported conversation"
        var record = ConversationRecord(name: firstName, messages: messages)
        record.updatedAt = Date()
        // Keep the legacy file for a later launch if the import did not reach disk.
        if save(record) {
            try? FileManager.default.removeItem(at: oldURL)
        }
    }

    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private func applyRetentionLimit(to messages: [ChatMessage]) -> [ChatMessage] {
        let maxMessages = switch currentRetentionMode {
        case .sessionOnly, .unlimited:
            Self.maxMessages
        case .lastNTurns:
            min(Self.maxMessages, Self.maxTurns * 2)
        }

        guard messages.count > maxMessages else { return messages }
        return Array(messages.suffix(maxMessages))
    }

    /// Deletes all stored conversations and reports whether any could not be removed.
    private func purgeStoredConversations() {
        let fileManager = FileManager.default
        var targets = [legacyConversationFileURL()]
        var failed = false

        do {
            targets += try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch {
            failed = fileManager.fileExists(atPath: directory.path)
        }

        for file in targets where fileManager.fileExists(atPath: file.path) {
            do {
                try fileManager.removeItem(at: file)
            } catch {
                failed = true
            }
        }

        purgeErrorMessage = failed ? Self.purgeFailureMessage : nil
    }

    /// Sits beside the conversations directory (Application Support/grapfel/conversation.json
    /// by default), so an injected storage directory never touches the real user file.
    private func legacyConversationFileURL() -> URL {
        directory.deletingLastPathComponent().appendingPathComponent("conversation.json")
    }
}
