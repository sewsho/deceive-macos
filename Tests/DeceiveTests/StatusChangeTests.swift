import Network
import XCTest
@testable import Deceive

/// Checks what the chat server receives when the player changes their status, using a fake client and server.
/// Skipped unless DECEIVE_TEST_PFX points to the upstream certificate.
final class StatusChangeTests: XCTestCase {
    private let global = "<presence id='presence_1'><show>chat</show><games><league_of_legends><st>chat</st></league_of_legends></games></presence>"
    private let lobbyJoin = "<presence to='room@lobby.example/me'><show>chat</show></presence>"

    func testStatusChangeReachesServer() async throws {
        let received = try await receivedAfterGoingOffline(clientSends: [global])
        XCTAssertTrue(received.contains("<show>offline</show>"), "Server received: \(received)")
    }

    func testStatusChangeReachesServerAfterJoiningLobby() async throws {
        let received = try await receivedAfterGoingOffline(clientSends: [global, lobbyJoin])
        XCTAssertTrue(received.contains("<show>offline</show>"), "Server received: \(received)")
    }

    func testStatusChangeReachesServerAfterJoiningLobbyWithLobbyChatDisabled() async throws {
        let received = try await receivedAfterGoingOffline(clientSends: [global, lobbyJoin], lobbyChat: false)
        XCTAssertTrue(received.contains("<show>offline</show>"), "Server received: \(received)")
    }

    /// Appears online, sends `stanzas` from the client, switches to offline, and returns what the server got after that.
    private func receivedAfterGoingOffline(clientSends stanzas: [String], lobbyChat: Bool = true) async throws -> String {
        guard let path = ProcessInfo.processInfo.environment["DECEIVE_TEST_PFX"] else {
            throw XCTSkip("DECEIVE_TEST_PFX not set")
        }
        let identity = try ProxyCertificate.load(pfx: Data(contentsOf: URL(fileURLWithPath: path)))

        // The fake chat server is a second listener that only records what it is sent.
        let server = try ChatProxy(identity: identity)
        let recorder = Recorder()
        server.onConnection = { connection, _, _ in recorder.record(connection) }
        let serverPort = try await server.start()
        server.setUpstream(host: "unused", port: 0)

        let settings = Settings()
        settings.status = "chat"
        settings.connectToMuc = lobbyChat
        let proxy = try ChatProxy(identity: identity)
        let accepted = expectation(description: "Proxy accepted the client")
        var proxied: ProxiedConnection?
        proxy.onConnection = { incoming, host, port in
            proxied = ProxiedConnection(incoming: incoming, chatHost: host, chatPort: port, settings: settings)
            proxied?.start()
            accepted.fulfill()
        }
        let proxyPort = try await proxy.start()
        proxy.setUpstream(host: ConfigProxy.localhostDomain, port: Int(serverPort))

        let client = NWConnection(host: NWEndpoint.Host(ConfigProxy.localhostDomain),
                                  port: NWEndpoint.Port(rawValue: proxyPort)!, using: .tls)
        defer { client.cancel() }
        client.start(queue: DispatchQueue(label: "test.client"))
        await fulfillment(of: [accepted], timeout: 10)

        // Pause between stanzas so that each one arrives in a read of its own.
        for stanza in stanzas {
            client.send(content: Data(stanza.utf8), completion: .idempotent)
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertTrue(recorder.takeText().contains("presence_1"), "The initial presence never reached the server")

        settings.status = "offline"
        proxied?.updateStatus("offline")
        try await Task.sleep(nanoseconds: 500_000_000)
        return recorder.takeText()
    }
}

/// Collects everything received on a connection.
private final class Recorder {
    private let queue = DispatchQueue(label: "test.server")
    private var connection: NWConnection?
    private var data = Data()

    func record(_ connection: NWConnection) {
        queue.sync { self.connection = connection }
        connection.start(queue: queue)
        receive(on: connection)
    }

    /// Returns what was received since the last call.
    func takeText() -> String {
        queue.sync {
            defer { data = Data() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            self?.data.append(chunk ?? Data())
            if !isComplete, error == nil { self?.receive(on: connection) }
        }
    }
}
