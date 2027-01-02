// NetworkService+TestFlight.swift — proves a TestFlight install to the server
// (docs/architecture/collab-notes-protocol.md section 10). The server decides;
// this only supplies Apple's signed AppTransaction for the current session.

import Foundation
import StoreKit

enum TestFlightProof {
    static let timeout: TimeInterval = 3

    /// The signed AppTransaction of a TestFlight (sandbox) install, else nil, so
    /// App Store installs send nothing. Never `AppTransaction.refresh()`, which
    /// can prompt for an Apple sign-in.
    static func read() async -> String? {
        guard let result = try? await AppTransaction.shared,
              result.unsafePayloadValue.environment == .sandbox else { return nil }
        return result.jwsRepresentation
    }

    /// `read()`, but never holds the capabilities fetch back longer than `limit`.
    static func current(limit: TimeInterval = timeout,
                        read: @escaping () async -> String? = { await TestFlightProof.read() }) async -> String? {
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<String?, Never>? = continuation
            func answer(_ value: String?) {
                waiting?.resume(returning: value)
                waiting = nil
            }
            Task { answer(await read()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                answer(nil)
            }
        }
    }
}

extension NetworkService {
    /// POST /app/testflight. Best effort: a failure leaves the server's earlier
    /// answer for this session in place, and no answer means off.
    func sendTestFlightProof() async {
        guard let jws = await TestFlightProof.current() else { return }
        var request = URLRequest(url: url("/app/testflight"))
        request.httpMethod = "POST"
        request.timeoutInterval = Self.capabilitiesTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["jws": jws])
        _ = try? await URLSession.shared.data(for: request)
    }
}
