import XCTest

final class ChatViewModelTests: XCTestCase {
    private var tempDirectory: URL!
    private var testDefaults: UserDefaults!
    private var historyFileURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = try makeTemporaryDirectory()
        historyFileURL = tempDirectory.appendingPathComponent("conversation.json")
        testDefaults = makeTestUserDefaults()
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        historyFileURL = nil
        try super.tearDownWithError()
    }

    /// Keeps tests off ConversationStore.shared, which reads and writes real user data.
    @MainActor
    private func makeIsolatedStore() -> ConversationStore {
        ConversationStore(
            directory: tempDirectory.appendingPathComponent("store/conversations"),
            userDefaults: makeTestUserDefaults()
        )
    }

    @MainActor
    func testInitialState() {
        let vm = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)

        XCTAssertEqual(vm.prompt, "")
        XCTAssertTrue(vm.history.isEmpty)
        XCTAssertFalse(vm.isLoading)
        XCTAssertTrue(vm.attachedFiles.isEmpty)
        XCTAssertEqual(vm.options, .defaults)
        XCTAssertEqual(vm.finishReason, .stop)
        XCTAssertNil(vm.responseAnnotation)
        XCTAssertNil(vm.lastUsage)
    }

    @MainActor
    func testSendWithEmptyPromptDoesNothing() async {
        let client = MockLanguageModelClient()
        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.prompt = "   "

        await vm.send()

        XCTAssertTrue(client.capturedMessages.isEmpty)
        XCTAssertFalse(vm.isLoading)
        XCTAssertTrue(vm.history.isEmpty)
    }

    @MainActor
    func testSendNonStreamingAppendsAssistantResponseAndPersistsHistory() async throws {
        let client = MockLanguageModelClient()
        client.completeResult = CompletionResult(
            content: "Hello back",
            finishReason: .length,
            refusal: nil,
            usage: UsageInfo(promptTokens: 12, completionTokens: 34, totalTokens: 46)
        )

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = false
        vm.prompt = "hello"

        await vm.send()

        XCTAssertEqual(vm.history.map { $0.role }, [.user, .assistant])
        XCTAssertEqual(vm.history.map { $0.content }, ["hello", "Hello back"])
        XCTAssertEqual(vm.finishReason, FinishReason.length)
        XCTAssertEqual(vm.responseAnnotation, "Response was truncated at the token limit.")
        XCTAssertEqual(vm.lastUsage, UsageInfo(promptTokens: 12, completionTokens: 34, totalTokens: 46))
        XCTAssertEqual(vm.usageAnnotation, "46 tokens")
        XCTAssertEqual(vm.prompt, "")
        XCTAssertFalse(vm.isLoading)
        XCTAssertTrue(vm.attachedFiles.isEmpty)

        let reloaded = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        XCTAssertEqual(reloaded.history.map { $0.content }, ["hello", "Hello back"])
    }

    @MainActor
    func testSendErrorAppendsErrorMessageAndClearsTransientState() async {
        let client = MockLanguageModelClient()
        client.completeError = TestError.expectedFailure

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = false
        vm.prompt = "hello"
        vm.lastUsage = UsageInfo(promptTokens: 1, completionTokens: 1, totalTokens: 2)
        vm.responseAnnotation = "stale"

        await vm.send()

        XCTAssertEqual(vm.history.count, 2)
        XCTAssertEqual(vm.history[0].content, "hello")
        XCTAssertEqual(vm.history[1].content, "Error: Expected failure")
        XCTAssertEqual(vm.finishReason, FinishReason.stop)
        XCTAssertNil(vm.responseAnnotation)
        XCTAssertNil(vm.lastUsage)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.prompt, "")
    }

    @MainActor
    func testClearHistoryResetsStateAndDeletesPersistedFile() throws {
        let existing = [
            ChatMessage(role: .user, content: "one"),
            ChatMessage(role: .assistant, content: "two"),
        ]
        try JSONEncoder().encode(existing).write(to: historyFileURL)

        let vm = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.prompt = "pending"
        vm.streamingContent = "partial"
        vm.attachedFiles = [tempDirectory.appendingPathComponent("file.txt")]
        vm.finishReason = FinishReason.length
        vm.responseAnnotation = "annotation"
        vm.lastUsage = UsageInfo(promptTokens: 2, completionTokens: 3, totalTokens: 5)

        XCTAssertEqual(vm.history, existing)

        vm.clearHistory()

        XCTAssertTrue(vm.history.isEmpty)
        XCTAssertEqual(vm.prompt, "")
        XCTAssertEqual(vm.streamingContent, "")
        XCTAssertTrue(vm.attachedFiles.isEmpty)
        XCTAssertEqual(vm.finishReason, FinishReason.stop)
        XCTAssertNil(vm.responseAnnotation)
        XCTAssertNil(vm.lastUsage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFileURL.path))
    }

    @MainActor
    func testSendIncludesTruncatedAttachmentContentWhenBudgetExceeded() async throws {
        let client = MockLanguageModelClient()
        client.completeResult = CompletionResult(content: "done", finishReason: .stop, refusal: nil, usage: nil)

        let fileURL = tempDirectory.appendingPathComponent("huge.txt")
        let oversizedText = String(repeating: "a", count: ChatViewModel.fileContentCharBudget + 500)
        try writeFile(at: fileURL, contents: oversizedText)

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = false
        vm.prompt = "summarize this"
        vm.attachedFiles = [fileURL]

        XCTAssertTrue(vm.attachedFilesExceedBudget)

        await vm.send()

        XCTAssertEqual(client.capturedMessages.count, 1)
        let sentContent = try XCTUnwrap(client.capturedMessages.first?.content)
        XCTAssertTrue(sentContent.contains("<file name=\"huge.txt\">"))
        XCTAssertTrue(sentContent.contains("[truncated]"))
        XCTAssertTrue(sentContent.hasSuffix("\n\nsummarize this"))
    }

    @MainActor
    func testSendStreamingCollectsTokensDoneEventAndUsage() async {
        let client = MockLanguageModelClient()
        let events: [StreamEvent] = [
            .token("Hel"),
            .replacement("Help"),
            .token("ful"),
            .done(finishReason: FinishReason.contentFilter, refusal: "Filtered"),
            .usage(UsageInfo(promptTokens: 3, completionTokens: 4, totalTokens: 7)),
        ]
        client.streamEvents = events

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = true
        vm.prompt = "hello"

        await vm.send()

        XCTAssertEqual(vm.history.count, 2)
        XCTAssertEqual(vm.history[1].content, "Helpful")
        XCTAssertEqual(vm.finishReason, FinishReason.contentFilter)
        XCTAssertEqual(vm.lastUsage, UsageInfo(promptTokens: 3, completionTokens: 4, totalTokens: 7))
        XCTAssertNil(vm.responseAnnotation)
    }

    @MainActor
    func testStreamingCancellationPersistsPartialAssistantResponse() async {
        let client = MockLanguageModelClient()
        client.streamEvents = [.token("Partial")]
        client.streamError = CancellationError()

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = true
        vm.prompt = "hello"

        await vm.send()

        XCTAssertEqual(vm.history.map(\.role), [.user, .assistant])
        XCTAssertEqual(vm.history.map(\.content), ["hello", "Partial"])
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.streamingContent, "")

        let reloaded = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        XCTAssertEqual(reloaded.history.map(\.content), ["hello", "Partial"])
    }

    @MainActor
    func testStreamingCancellationWithoutAssistantTokensRemovesPendingUserMessage() async {
        let client = MockLanguageModelClient()
        client.streamError = CancellationError()

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = true
        vm.prompt = "hello"

        await vm.send()

        XCTAssertTrue(vm.history.isEmpty)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.streamingContent, "")

        let reloaded = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        XCTAssertTrue(reloaded.history.isEmpty)
    }

    @MainActor
    func testSendErrorPersistsErrorConversationState() async {
        let client = MockLanguageModelClient()
        client.completeError = TestError.expectedFailure

        let vm = ChatViewModel(modelClient: client, conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        vm.options.streaming = false
        vm.prompt = "hello"

        await vm.send()

        let reloaded = ChatViewModel(conversationStore: makeIsolatedStore(), historyFileURL: historyFileURL, userDefaults: testDefaults)
        XCTAssertEqual(reloaded.history.map(\.content), ["hello", "Error: Expected failure"])
    }

    @MainActor
    func testStreamingCancellationSavesBackToOriginalConversationAfterSwitch() async throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        let store = ConversationStore(directory: directory, userDefaults: defaults)

        let first = ConversationRecord(
            name: "First",
            messages: [ChatMessage(role: .user, content: "Old one")]
        )
        let second = ConversationRecord(
            name: "Second",
            messages: [ChatMessage(role: .user, content: "Old two")]
        )
        store.save(first)
        store.save(second)
        store.activate(first.id)

        let client = ControlledStreamLanguageModelClient()

        let vm = ChatViewModel(modelClient: client, conversationStore: store, userDefaults: testDefaults)
        vm.loadConversation(first)
        vm.options.streaming = true
        vm.prompt = "hello"

        vm.beginSend()

        while client.continuation == nil {
            await Task.yield()
        }

        client.continuation?.yield(.token("Partial"))
        while vm.streamingContent != "Partial" {
            await Task.yield()
        }

        store.activate(second.id)
        vm.loadConversation(second)
        client.continuation?.finish(throwing: CancellationError())

        while store.conversations.first(where: { $0.id == first.id })?.messages.count != 3 {
            await Task.yield()
        }

        let firstRecord = try XCTUnwrap(store.conversations.first(where: { $0.id == first.id }))
        let secondRecord = try XCTUnwrap(store.conversations.first(where: { $0.id == second.id }))

        XCTAssertEqual(firstRecord.messages.map(\.content), ["Old one", "hello", "Partial"])
        XCTAssertEqual(secondRecord.messages.map(\.content), ["Old two"])
        XCTAssertEqual(vm.history.map(\.content), ["Old two"])
    }

    // Gap 3: deleting the active conversation while a stream is in-flight must not
    // leave a ghost record in the store once the stream settles.
    @MainActor
    func testDeleteActiveConversationWhileStreamInFlightLeavesNoGhostRecord() async throws {
        let directory = try makeStorageDirectory()
        let defaults = makeTestUserDefaults()
        defaults.set(RetentionMode.unlimited.rawValue, forKey: UserDefaultsKey.retentionMode)
        let store = ConversationStore(directory: directory, userDefaults: defaults)

        let target = ConversationRecord(name: "Target", messages: [ChatMessage(role: .user, content: "hello")])
        store.save(target)
        store.activate(target.id)

        let client = ControlledStreamLanguageModelClient()
        let vm = ChatViewModel(modelClient: client, conversationStore: store, userDefaults: testDefaults)
        vm.loadConversation(target)
        vm.options.streaming = true
        vm.prompt = "go"
        vm.beginSend()

        while client.continuation == nil { await Task.yield() }
        client.continuation?.yield(.token("Hi"))
        while vm.streamingContent != "Hi" { await Task.yield() }

        // Delete the target conversation while the stream is in-flight.
        store.delete(target)
        XCTAssertNil(store.conversations.first(where: { $0.id == target.id }))

        // Finish the stream and let the save attempt settle.
        client.continuation?.finish(throwing: CancellationError())
        for _ in 0..<50 { await Task.yield() }

        // The deleted conversation must not reappear in the store.
        XCTAssertNil(store.conversations.first(where: { $0.id == target.id }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: target.id).path))
    }

    // The other ordering of the in-flight delete: the reply completes normally.
    @MainActor
    func testReplyCompletingAfterConversationIsDeletedLeavesNoGhostRecord() async throws {
        let store = makeIsolatedStore()
        let target = try XCTUnwrap(store.active)
        let client = ControlledStreamLanguageModelClient()
        let vm = ChatViewModel(modelClient: client, conversationStore: store, userDefaults: testDefaults)
        vm.options.streaming = true
        vm.prompt = "go"
        let send = Task { await vm.send() }

        while client.continuation == nil { await Task.yield() }
        store.delete(target)
        client.continuation?.yield(.token("Late reply"))
        client.continuation?.finish()
        await send.value

        XCTAssertFalse(store.conversations.contains { $0.id == target.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: target.id).path))
    }

    // Covers a reply that finishes before the switch's cancellation reaches it.
    @MainActor
    func testReplyCompletingAfterSwitchIsSavedToItsOriginalConversation() async throws {
        let store = makeIsolatedStore()
        let first = try XCTUnwrap(store.active)
        let client = ControlledStreamLanguageModelClient()
        let vm = ChatViewModel(modelClient: client, conversationStore: store, userDefaults: testDefaults)
        vm.options.streaming = true
        vm.prompt = "hello"
        let send = Task { await vm.send() }

        while client.continuation == nil { await Task.yield() }
        store.createAndActivate()
        let second = try XCTUnwrap(store.active)
        vm.loadConversation(second)
        client.continuation?.yield(.token("Done"))
        client.continuation?.finish()
        await send.value

        let saved = try XCTUnwrap(store.conversations.first { $0.id == first.id })
        XCTAssertEqual(saved.messages.map(\.content), ["hello", "Done"])
        XCTAssertEqual(saved.name, "hello")
        XCTAssertTrue(store.conversations.first { $0.id == second.id }?.messages.isEmpty == true)
        XCTAssertTrue(vm.history.isEmpty)
    }

    @MainActor
    func testPreferencesComeFromInjectedDefaults() async {
        let defaults = makeTestUserDefaults()
        defaults.set(0.3, forKey: UserDefaultsKey.defaultTemperature)
        let client = MockLanguageModelClient()
        let vm = ChatViewModel(
            modelClient: client,
            conversationStore: makeIsolatedStore(),
            historyFileURL: historyFileURL,
            userDefaults: defaults
        )
        defaults.set(true, forKey: UserDefaultsKey.permissiveContentTransformations)
        vm.options.streaming = false
        vm.prompt = "hello"

        await vm.send()

        XCTAssertEqual(vm.options.temperature, 0.3)
        XCTAssertEqual(client.capturedSettings?.permissiveContentTransformations, true)
    }
}
