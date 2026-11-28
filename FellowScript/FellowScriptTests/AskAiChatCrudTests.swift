// AskAiChatCrudTests.swift — task 20261127-ask-ai-chat-crud.
// Rename/delete of Ask AI chats: title rules, both view models (success, failure,
// 404), the deleted-chat fallback, the empty state and the last-visited store.

import XCTest
@testable import FellowScript

@MainActor
final class AskAiChatTitleTests: XCTestCase {
    func test_normalize_collapsesWhitespaceAndDropsControls() {
        XCTAssertEqual(AskAiChatTitle.normalize("  a\t\n b\u{00A0}\u{001C} c\u{0000} "), "a b c")
    }
    func test_empty_includesInvisibleFormatOnly() {
        XCTAssertTrue(AskAiChatTitle.isEmpty(AskAiChatTitle.normalize("   ")))
        XCTAssertTrue(AskAiChatTitle.isEmpty(AskAiChatTitle.normalize("\u{200B} \u{2060}")))
        XCTAssertFalse(AskAiChatTitle.isEmpty("a"))
    }
    func test_length_countsScalarsNotGraphemes() {
        XCTAssertEqual(AskAiChatTitle.length(String(repeating: "\u{1F600}", count: 80)), 80)
        // One grapheme cluster, five code points.
        XCTAssertEqual(AskAiChatTitle.length("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"), 5)
    }
}

@MainActor
final class AskAiChatCrudViewModelTests: XCTestCase {
    private var suite: UserDefaults!
    private var userId = ""

    override func setUp() {
        super.setUp()
        suite = UserDefaults(suiteName: "AskAiChatCrudTests")
        suite.removePersistentDomain(forName: "AskAiChatCrudTests")
        userId = "crud-\(UUID().uuidString)"
    }

    private func store() -> AgentLastVisitedChatStore { AgentLastVisitedChatStore(defaults: suite) }
    private func chat(_ id: String, _ title: String = "T") -> FSAgentChat { FSAgentChat(id: id, title: title) }
    private var cacheKey: String { "askAiChats:\(userId)" }
    private func cachedIds() async -> [String]? {
        let list: [FSAgentChat]? = await DiskCache.shared.load([FSAgentChat].self, forKey: cacheKey)
        return list?.map(\.id)
    }

    private func thread(_ service: ThrowingTestDataService) async -> AgentChatViewModel {
        service.wsBaseOverride = "ws://127.0.0.1:1"   // never reachable: no real socket
        let vm = AgentChatViewModel(lastVisited: store())
        await vm.load(service: service, agentId: FSAgent.askAiId, userId: userId, chatsEnabled: true)
        return vm
    }

    private func list(_ service: ThrowingTestDataService) async -> ChatViewModel {
        let vm = ChatViewModel()
        vm.capabilities = FSCapabilities(features: ["ask_ai_default_agent": true], exploreLink: nil, termsCurrent: true)
        vm.lastVisitedChats = store()
        await vm.load(service: service, userId: userId)
        return vm
    }

    // MARK: last visited

    func test_lastVisitedRemove_onlyMatchingId() {
        store().set("a", userId: userId, agentId: FSAgent.askAiId)
        store().remove("b", userId: userId, agentId: FSAgent.askAiId)
        XCTAssertEqual(store().chatId(userId: userId, agentId: FSAgent.askAiId), "a")
        store().remove("a", userId: userId, agentId: FSAgent.askAiId)
        XCTAssertNil(store().chatId(userId: userId, agentId: FSAgent.askAiId))
    }

    // MARK: thread view model

    func test_thread_rename_success_updatesListAndCache() async throws {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        try await vm.renameChat("b", title: "New")
        XCTAssertEqual(vm.chats.map(\.title), ["T", "New"])
        let cached = await cachedIds()
        XCTAssertEqual(cached, ["a", "b"])
        vm.disconnect()
    }

    func test_thread_failure_keepsEverything() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        service.deleteAgentChatError = AppError.networkError("offline")
        service.renameAgentChatError = AppError.networkError("offline")
        do { try await vm.deleteChat("a"); XCTFail("must throw") } catch {}
        do { try await vm.renameChat("a", title: "x"); XCTFail("must throw") } catch {}
        XCTAssertEqual(vm.chats, [chat("a"), chat("b")])
        XCTAssertEqual(vm.activeChatId, "a")
        vm.disconnect()
    }

    func test_thread_deleteActive_fallsBack_thenEmpty_thenStartAgain() async throws {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        try await vm.deleteChat("a")
        XCTAssertEqual(vm.activeChatId, "b")
        XCTAssertNil(vm.chatUnavailableNotice)
        try await vm.deleteChat("b")
        XCTAssertTrue(vm.hasNoChats)
        XCTAssertNil(vm.activeChatId)
        XCTAssertNil(store().chatId(userId: userId, agentId: FSAgent.askAiId))
        vm.sendMessage(text: "hi")
        XCTAssertTrue(vm.messages.isEmpty, "nothing is sent without a chat")
        service.createAgentChatResult = chat("c")
        service.agentChatsResult = [chat("c")]
        await vm.createChat()
        XCTAssertFalse(vm.hasNoChats)
        XCTAssertEqual(vm.activeChatId, "c")
        vm.disconnect()
    }

    func test_thread_delete404_refreshesAndFallsBack() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        service.deleteAgentChatError = AgentChatMutationError.notFound
        service.agentChatsResult = [chat("b")]
        do { try await vm.deleteChat("a"); XCTFail("must throw") } catch {
            XCTAssertEqual(error as? AgentChatMutationError, .notFound)
        }
        XCTAssertEqual(vm.chats.map(\.id), ["b"])
        XCTAssertEqual(vm.activeChatId, "b")
        XCTAssertNil(vm.chatUnavailableNotice, "the requesting surface shows the notice")
        vm.disconnect()
    }

    func test_thread_emptyList_isEmptyState() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = []
        let vm = await thread(service)
        XCTAssertTrue(vm.hasNoChats)
        XCTAssertTrue(service.fetchAgentMessagesChatIds.isEmpty)
        vm.disconnect()
    }

    func test_thread_chatNotFoundFrame_restoresDraft_andFallsBack() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        vm.sendMessage(text: "lost words")
        service.agentChatsResult = [chat("b")]
        vm.handleSocketText(#"{"role":"error","code":"chat_not_found","chat_id":"","content":"gone"}"#)
        XCTAssertEqual(vm.restoredDraft, "lost words")
        XCTAssertFalse(vm.messages.contains { $0.text == "gone" })
        await vm.chatGone("a")
        for _ in 0..<50 where vm.activeChatId != "b" { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(vm.activeChatId, "b")
        XCTAssertEqual(vm.chatUnavailableNotice, "That chat is no longer available.")
        vm.disconnect()
    }

    func test_thread_gone_refreshFails_keepsListAndBlocks_thenRecovers() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        service.agentChatsError = AppError.networkError("offline")
        await vm.chatGone("a")
        XCTAssertEqual(vm.chats.map(\.id), ["a", "b"])
        XCTAssertTrue(vm.isSendBlocked)
        service.agentChatsError = nil
        service.agentChatsResult = [chat("b")]
        await vm.loadChats()
        XCTAssertEqual(vm.activeChatId, "b")
        XCTAssertFalse(vm.isSendBlocked)
        vm.disconnect()
    }

    func test_thread_goneFrameForOtherChat_leavesOpenChatAlone() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await thread(service)
        vm.sendMessage(text: "for a")
        await vm.selectChat("b")
        service.agentChatsResult = [chat("b")]
        vm.handleSocketText(#"{"role":"error","code":"chat_not_found","chat_id":"a","content":"gone"}"#)
        XCTAssertNil(vm.restoredDraft)
        for _ in 0..<50 where vm.chats.count != 1 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(vm.chats.map(\.id), ["b"])
        XCTAssertEqual(vm.activeChatId, "b")
        XCTAssertNil(vm.chatUnavailableNotice)
        vm.disconnect()
    }

    // MARK: list view model

    func test_list_delete_success_updatesListCacheAndLastVisited() async throws {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await list(service)
        store().set("a", userId: userId, agentId: FSAgent.askAiId)
        try await vm.deleteAskAiChat("a", userId: userId)
        XCTAssertEqual(vm.askAiChats.map(\.id), ["b"])
        let cached = await cachedIds()
        XCTAssertEqual(cached, ["b"])
        XCTAssertNil(store().chatId(userId: userId, agentId: FSAgent.askAiId))
    }

    func test_list_failure_keepsListAndCache() async {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a")]
        let vm = await list(service)
        service.deleteAgentChatError = AppError.networkError("offline")
        do { try await vm.deleteAskAiChat("a", userId: userId); XCTFail("must throw") } catch {}
        XCTAssertEqual(vm.askAiChats.map(\.id), ["a"])
        let cached = await cachedIds()
        XCTAssertEqual(cached, ["a"])
    }

    func test_list_rename_and_404() async throws {
        let service = ThrowingTestDataService()
        service.agentChatsResult = [chat("a"), chat("b")]
        let vm = await list(service)
        try await vm.renameAskAiChat("a", title: "New", userId: userId)
        XCTAssertEqual(vm.askAiChats.first?.title, "New")
        service.renameAgentChatError = AgentChatMutationError.notFound
        service.agentChatsResult = [chat("a", "New")]
        do { try await vm.renameAskAiChat("b", title: "x", userId: userId); XCTFail("must throw") } catch {}
        XCTAssertEqual(vm.askAiChats.map(\.id), ["a"])
    }
}
