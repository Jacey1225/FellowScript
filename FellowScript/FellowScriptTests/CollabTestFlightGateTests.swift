// CollabTestFlightGateTests.swift — task 20270102-collab-testflight-gate.
// What the client does when the server turns live editing off under it: the
// socket closes 4404, the gate is asked again, and unsent text must survive.
// The server is a local WebSocket listener that only ever closes with 4404.

import XCTest
import Network
@testable import FellowScript

private final class RefusingSocket {
    private let listener: NWListener
    private var open: [NWConnection] = []
    private(set) var connections = 0
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.refuse(connection) }
        }
        listener.start(queue: .main)
    }

    private func refuse(_ connection: NWConnection) {
        connections += 1
        open.append(connection)
        connection.start(queue: .main)
        // Close only after the client's hello, as the real server does.
        connection.receiveMessage { _, _, _, _ in
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = .privateCode(4404)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
            connection.send(content: nil, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    func stop() { listener.cancel(); open.forEach { $0.cancel() } }
}

@MainActor
final class CollabTestFlightGateTests: XCTestCase {

    private var root: URL!
    private var server: RefusingSocket!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        server = try RefusingSocket()
        try await wait { self.server.port != 0 }
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func wait(_ seconds: Double = 5, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return XCTFail("condition not met in \(seconds)s") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// A session holding text the server never acknowledged.
    private func session(gate: Bool?) throws -> (LiveNoteSession, NoteDraftStore) {
        let store = NoteDraftStore(root: root)
        let document = try CollabDocument(bundle: NoteSyncEnvironment.bundleSource)
        try document.edit([.insert(at: 0, text: "typed and unsent", style: NoteStyle())])
        _ = store.savePending(LivePending(noteId: "n1", epoch: "e", clientId: document.clientID,
                                          state: document.state, ackedClock: 0), userId: "u1")
        let session = try LiveNoteSession(noteId: "n1", userId: "u1", wsBase: "ws://127.0.0.1:\(server.port)",
                                          bundle: NoteSyncEnvironment.bundleSource, store: store)
        session.recheckGate = { gate }
        return (session, store)
    }

    func test_flagTurnedOffMidEdit_keepsUnsentTextOnDisk() async throws {
        let (live, store) = try session(gate: false)
        live.start()
        try await wait { live.ended != nil }
        XCTAssertEqual(live.ended, .featureOff)
        XCTAssertEqual(server.connections, 1)
        XCTAssertTrue(live.isUnacked)
        live.stop()
        XCTAssertNotNil(store.pending("n1", userId: "u1"))
        XCTAssertEqual(live.document.body.plainText, "typed and unsent")

        // Reopened later with the flag still off: the text is still there.
        let reopened = try CollabDocument(bundle: NoteSyncEnvironment.bundleSource,
                                          clientID: try XCTUnwrap(store.pending("n1", userId: "u1")).clientId)
        _ = try reopened.apply(try XCTUnwrap(store.pending("n1", userId: "u1")).state)
        XCTAssertEqual(reopened.body.plainText, "typed and unsent")
    }

    /// On and refused twice is a real refusal; the text goes to a recovery item.
    func test_refusedTwiceWithFeatureOn_keepsTextAsRecovery() async throws {
        let (live, store) = try session(gate: true)
        live.start()
        try await wait { live.ended != nil }
        XCTAssertEqual(live.ended, .unavailable)
        XCTAssertEqual(server.connections, 2)
        XCTAssertEqual(store.recoveries(userId: "u1").map(\.text), ["typed and unsent"])
    }

    func test_gateUnknown_retriesAndKeepsText() async throws {
        let (live, store) = try session(gate: nil)
        live.start()
        try await wait { self.server.connections >= 2 }
        XCTAssertNil(live.ended)
        XCTAssertNotNil(store.pending("n1", userId: "u1"))
        live.stop()
    }

    func test_proofReadNeverHoldsTheCapabilitiesFetch() async {
        let started = Date()
        let slow = await TestFlightProof.current(limit: 0.2) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return "late"
        }
        XCTAssertNil(slow)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        let fast = await TestFlightProof.current(limit: 2) { "jws" }
        XCTAssertEqual(fast, "jws")
    }

    /// A simulator is an Xcode environment, never TestFlight: nothing is sent.
    func test_nonSandboxInstall_hasNoProof() async {
        let proof = await TestFlightProof.current()
        XCTAssertNil(proof)
    }
}
