// Account/HighlightSharingModel.swift -- task 20261227-joined-highlights-fellowship.
// "Share my highlights". Shows only the server-confirmed value: a failed save
// keeps the old value and shows an inline error; a failed load disables the
// switch. Used by the Account row, the Fellowship sheet/panel card and the
// one-time prompt, so they can't disagree.

import SwiftUI
import Combine

@MainActor
final class HighlightSharingModel: ObservableObject {
    /// nil until the server confirms a value.
    @Published private(set) var share: Bool? = nil
    @Published private(set) var asked = true
    /// false when the server predates the setting: the UI hides it.
    @Published private(set) var supported = true
    @Published private(set) var loadFailed = false
    @Published private(set) var saving = false
    @Published var saveError: String? = nil

    private var userId = ""
    private var generation = 0

    /// An existing account that has never answered.
    var needsPrompt: Bool { supported && share != nil && !asked }

    func reset() {
        generation += 1
        userId = ""
        share = nil
        asked = true
        supported = true
        loadFailed = false
        saving = false
        saveError = nil
    }

    func load(service: DataServiceProtocol, userId: String) async {
        guard !userId.isEmpty else { return }
        if userId != self.userId { reset(); self.userId = userId }
        let gen = generation
        do {
            let value = try await service.fetchHighlightSharing(userId: userId)
            guard gen == generation, !saving else { return }
            if let value {
                share = value.share_highlights
                asked = value.asked
                supported = true
            } else {
                supported = false
            }
            loadFailed = false
        } catch {
            guard gen == generation else { return }
            if share == nil { loadFailed = true }
        }
    }

    @discardableResult
    func set(_ value: Bool, service: DataServiceProtocol, userId: String) async -> Bool {
        guard !userId.isEmpty, !saving else { return false }
        if userId != self.userId { reset(); self.userId = userId }
        saving = true
        saveError = nil
        let gen = generation
        do {
            try await service.setHighlightSharing(userId: userId, share: value)
            guard gen == generation else { return false }
            share = value
            asked = true
            saving = false
            return true
        } catch {
            guard gen == generation else { return false }
            saving = false
            saveError = "Couldn't save. Please try again."
            return false
        }
    }
}
