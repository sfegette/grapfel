import XCTest

final class ConversationStoreRetentionTests: XCTestCase {
    @MainActor
    func testSessionOnlyModeDoesNotPersistConversationFiles() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        let record = ConversationRecord(
            name: "Ephemeral",
            messages: [ChatMessage(role: .user, content: "Hello")]
        )

        store.save(record)

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: record.id).path))
    }

    @MainActor
    func testLastNTurnsModeCapsPersistedMessages() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.lastNTurns.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        let messages = (0..<(ConversationStore.maxTurns * 2 + 4)).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, content: "Message \(index)")
        }
        let record = ConversationRecord(name: "Trimmed", messages: messages)

        store.save(record)

        let data = try Data(contentsOf: store.fileURL(for: record.id))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let savedRecord = try decoder.decode(ConversationRecord.self, from: data)

        XCTAssertEqual(savedRecord.messages.count, ConversationStore.maxTurns * 2)
        XCTAssertEqual(savedRecord.messages.first?.content, "Message 4")
    }

    @MainActor
    func testSessionOnlyModePurgesExistingStoredConversationsOnInit() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)

        let initialStore = ConversationStore(directory: directory, userDefaults: defaults)
        let record = ConversationRecord(
            name: "Persisted",
            messages: [ChatMessage(role: .user, content: "Hello")]
        )
        initialStore.save(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: initialStore.fileURL(for: record.id).path))

        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)
        let purgingStore = ConversationStore(directory: directory, userDefaults: defaults)

        XCTAssertFalse(FileManager.default.fileExists(atPath: purgingStore.fileURL(for: record.id).path))
        XCTAssertEqual(purgingStore.conversations.count, 1)
    }

    @MainActor
    func testFailedDiskWriteDoesNotReplaceInMemoryConversationState() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        var record = ConversationRecord(
            name: "Stable",
            messages: [ChatMessage(role: .user, content: "Original")]
        )
        store.save(record)
        XCTAssertEqual(store.conversations.first?.messages.first?.content, "Original")

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }

        record.messages = [ChatMessage(role: .user, content: "Updated")]
        store.save(record)

        XCTAssertEqual(store.conversations.first?.messages.first?.content, "Original")

        let data = try Data(contentsOf: store.fileURL(for: record.id))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persistedRecord = try decoder.decode(ConversationRecord.self, from: data)
        XCTAssertEqual(persistedRecord.messages.first?.content, "Original")
    }

    @MainActor
    func testSwitchingToSessionOnlyKeepsOnlyActiveConversationInMemory() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        let first = ConversationRecord(
            name: "First",
            messages: [ChatMessage(role: .user, content: "One")]
        )
        let second = ConversationRecord(
            name: "Second",
            messages: [ChatMessage(role: .user, content: "Two")]
        )
        store.save(first)
        store.save(second)
        store.activate(first.id)

        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        XCTAssertEqual(store.conversations.map(\.id), [first.id])
        XCTAssertEqual(store.activeID, first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: first.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: second.id).path))
    }

    // Gap 1a: applyRetentionMode(.lastNTurns) caps messages in existing conversations.
    @MainActor
    func testApplyRetentionModeLastNTurnsCapsExistingMessages() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        let messages = (0..<(ConversationStore.maxTurns * 2 + 4)).map { i in
            ChatMessage(role: i.isMultiple(of: 2) ? .user : .assistant, content: "msg\(i)")
        }
        let record = ConversationRecord(name: "Long", messages: messages)
        store.save(record)

        defaults.set(RetentionMode.lastNTurns.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        let saved = try XCTUnwrap(store.conversations.first(where: { $0.id == record.id }))
        XCTAssertEqual(saved.messages.count, ConversationStore.maxTurns * 2)
        XCTAssertEqual(saved.messages.first?.content, "msg4")
    }

    // Gap 1b: applyRetentionMode(.unlimited) re-saves with maxMessages cap.
    @MainActor
    func testApplyRetentionModeUnlimitedPreservesMessagesUpToCap() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.lastNTurns.rawValue, forKey: UserDefaultsKey.retentionMode)

        let store = ConversationStore(directory: directory, userDefaults: defaults)
        let messages = (0..<ConversationStore.maxTurns * 2).map { i in
            ChatMessage(role: i.isMultiple(of: 2) ? .user : .assistant, content: "msg\(i)")
        }
        let record = ConversationRecord(name: "Capped", messages: messages)
        store.save(record)

        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        let saved = try XCTUnwrap(store.conversations.first(where: { $0.id == record.id }))
        XCTAssertEqual(saved.messages.count, ConversationStore.maxTurns * 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: record.id).path))
    }

    // Gap 2: in-memory state is always updated after a successful write, even if the
    // best-effort temporary-file permission change fails. Regression test for the M1 fix.
    @MainActor
    func testSaveUpdatesInMemoryStateWhenTemporaryFilePermissionsFail() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        var shouldFailPermissionChange = false

        let store = ConversationStore(
            directory: directory,
            userDefaults: defaults,
            setTemporaryFilePermissions: { url in
                if shouldFailPermissionChange {
                    throw TestError.expectedFailure
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        )
        var record = ConversationRecord(name: "V1", messages: [ChatMessage(role: .user, content: "first")])
        store.save(record)
        XCTAssertEqual(store.conversations.first(where: { $0.id == record.id })?.messages.first?.content, "first")

        shouldFailPermissionChange = true
        record.messages = [ChatMessage(role: .user, content: "second")]
        store.save(record)

        // In-memory state must reflect the new content when the permission change fails.
        XCTAssertEqual(store.conversations.first(where: { $0.id == record.id })?.messages.first?.content, "second")

        let data = try Data(contentsOf: store.fileURL(for: record.id))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let persisted = try decoder.decode(ConversationRecord.self, from: data)
        XCTAssertEqual(persisted.messages.first?.content, "second")
    }

    @MainActor
    func testFailedReplacementCleansTemporaryFileAndShowsSaveWarning() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        var shouldFailReplacement = false
        let store = ConversationStore(
            directory: directory,
            userDefaults: defaults,
            replaceItemAt: { destination, replacement in
                if shouldFailReplacement {
                    throw TestError.expectedFailure
                }
                return try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
            }
        )
        var record = ConversationRecord(
            name: "Stable",
            messages: [ChatMessage(role: .user, content: "Original")]
        )
        store.save(record)

        shouldFailReplacement = true
        record.messages = [ChatMessage(role: .user, content: "Updated")]
        store.save(record)

        XCTAssertEqual(store.conversations.first(where: { $0.id == record.id })?.messages.first?.content, "Original")
        XCTAssertEqual(store.persistenceErrorMessage, ConversationStore.persistenceFailureMessage)

        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.allSatisfy { $0.pathExtension == "json" })

        let data = try Data(contentsOf: store.fileURL(for: record.id))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persisted = try decoder.decode(ConversationRecord.self, from: data)
        XCTAssertEqual(persisted.messages.first?.content, "Original")
    }

    @MainActor
    func testFailedSaveOfNewConversationStillLeavesAnActiveRecord() throws {
        let directory = try makeStorageDirectory()
        var shouldFailReplacement = false
        let store = ConversationStore(
            directory: directory,
            userDefaults: makeTestUserDefaults(),
            replaceItemAt: { destination, replacement in
                if shouldFailReplacement { throw TestError.expectedFailure }
                return try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
            }
        )
        let previousID = store.activeID

        shouldFailReplacement = true
        store.createAndActivate()

        XCTAssertNotEqual(store.activeID, previousID)
        XCTAssertNotNil(store.active)
        XCTAssertEqual(store.persistenceErrorMessage, ConversationStore.persistenceFailureMessage)
    }

    @MainActor
    func testFailedResaveOnRetentionChangeKeepsSessionConversationInMemory() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)
        let store = ConversationStore(
            directory: directory,
            userDefaults: defaults,
            replaceItemAt: { _, _ in throw TestError.expectedFailure }
        )
        let record = ConversationRecord(name: "Only copy", messages: [ChatMessage(role: .user, content: "Keep me")])
        store.save(record)
        store.activate(record.id)

        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        XCTAssertEqual(store.active?.id, record.id)
        XCTAssertEqual(store.active?.messages.first?.content, "Keep me")
    }

    @MainActor
    func testLegacyConversationBesideStorageDirectoryIsImportedThenRemoved() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        try JSONEncoder().encode([ChatMessage(role: .user, content: "Legacy prompt")]).write(to: legacyURL)

        let store = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults()
        )

        XCTAssertEqual(store.active?.messages.map(\.content), ["Legacy prompt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @MainActor
    func testFailedLegacyImportStaysListedExportedAndResaved() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        try JSONEncoder().encode([ChatMessage(role: .user, content: "Legacy prompt")]).write(to: legacyURL)
        var shouldFail = true
        let store = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults(),
            replaceItemAt: { destination, replacement in
                if shouldFail { throw TestError.expectedFailure }
                return try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
            }
        )

        XCTAssertTrue(store.sessionConversations.contains { $0.messages.map(\.content) == ["Legacy prompt"] })

        shouldFail = false
        store.applyRetentionMode()

        let imported = try XCTUnwrap(store.sessionConversations.first { $0.messages.map(\.content) == ["Legacy prompt"] })
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: imported.id).path))
        XCTAssertNil(store.unsaved[imported.id])
    }

    @MainActor
    func testLegacyConversationIsKeptWhenImportCannotBeSaved() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        try JSONEncoder().encode([ChatMessage(role: .user, content: "Legacy prompt")]).write(to: legacyURL)

        _ = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults(),
            replaceItemAt: { _, _ in throw TestError.expectedFailure }
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @MainActor
    func testSavedConversationsReloadNewestFirstWithOwnerOnlyPermissions() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        let store = ConversationStore(directory: directory, userDefaults: defaults)
        var older = ConversationRecord(name: "Older", messages: [ChatMessage(role: .user, content: "One")])
        older.updatedAt = Date(timeIntervalSinceNow: 60)
        var newer = ConversationRecord(name: "Newer", messages: [ChatMessage(role: .user, content: "Two")])
        newer.updatedAt = Date(timeIntervalSinceNow: 120)
        store.save(newer)
        store.save(older)

        let reloaded = ConversationStore(directory: directory, userDefaults: defaults)

        XCTAssertEqual(reloaded.conversations.prefix(2).map(\.name), ["Newer", "Older"])
        XCTAssertEqual(reloaded.activeID, newer.id)
        for (path, expected) in [(directory.path, 0o700), (reloaded.fileURL(for: newer.id).path, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
            XCTAssertEqual(permissions & 0o777, expected, path)
        }
    }

    @MainActor
    func testUndecodableLegacyConversationIsKept() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        let damaged = Data("not a conversation".utf8)
        try damaged.write(to: legacyURL)

        _ = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults()
        )

        XCTAssertEqual(try? Data(contentsOf: legacyURL), damaged)
    }

    @MainActor
    func testUnreadableLegacyConversationIsKept() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        try JSONEncoder().encode([ChatMessage(role: .user, content: "Locked")]).write(to: legacyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: legacyURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacyURL.path) }

        _ = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults()
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @MainActor
    func testEmptyLegacyConversationIsRemoved() throws {
        let root = try makeTemporaryDirectory()
        let legacyURL = root.appendingPathComponent("conversation.json")
        try Data("[]".utf8).write(to: legacyURL)

        _ = ConversationStore(
            directory: root.appendingPathComponent("conversations"),
            userDefaults: makeTestUserDefaults()
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @MainActor
    func testRetentionChangeKeepsWarningWhenALaterResaveSucceeds() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        var failingFile: String?
        var attempts: [String] = []
        let store = ConversationStore(
            directory: directory,
            userDefaults: defaults,
            replaceItemAt: { destination, replacement in
                attempts.append(destination.lastPathComponent)
                if destination.lastPathComponent == failingFile { throw TestError.expectedFailure }
                return try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
            }
        )
        var failing = ConversationRecord(name: "Re-saved first")
        failing.updatedAt = Date(timeIntervalSinceNow: 120)
        var succeeding = ConversationRecord(name: "Re-saved second")
        succeeding.updatedAt = Date(timeIntervalSinceNow: 60)
        store.save(failing)
        store.save(succeeding)
        failingFile = store.fileURL(for: failing.id).lastPathComponent
        attempts = []

        defaults.set(RetentionMode.lastNTurns.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        // The failure must come first, with successful saves after it.
        XCTAssertEqual(attempts.prefix(2), [
            store.fileURL(for: failing.id).lastPathComponent,
            store.fileURL(for: succeeding.id).lastPathComponent,
        ])
        XCTAssertEqual(store.persistenceErrorMessage, ConversationStore.persistenceFailureMessage)
    }

    @MainActor
    func testSessionOnlyPurgeFailureIsReported() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        let store = ConversationStore(directory: directory, userDefaults: defaults)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()
        XCTAssertEqual(store.purgeErrorMessage, ConversationStore.purgeFailureMessage, "Switching to session only")

        // The next launch retries, and a new session-only chat must not hide the failure.
        let relaunched = ConversationStore(directory: directory, userDefaults: defaults)
        XCTAssertEqual(relaunched.purgeErrorMessage, ConversationStore.purgeFailureMessage, "Launching in session only")
    }

    @MainActor
    func testPurgeWarningSurvivesALaterSuccessfulSave() throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        let store = ConversationStore(directory: directory, userDefaults: defaults)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        defaults.set(RetentionMode.sessionOnly.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.applyRetentionMode()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        store.createAndActivate()

        XCTAssertEqual(store.purgeErrorMessage, ConversationStore.purgeFailureMessage)
    }
}
