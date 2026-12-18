import Foundation

/// Silent backoff for consecutive wrong gallery passwords. State lives in the Keychain so
/// force-quitting and relaunching the app does not reset the cooldown.
final class UnlockRateLimiter {
    private struct State: Codable {
        var consecutiveFailures: Int = 0
        var cooldownUntil: Date = .distantPast
    }

    private static let account = "vault.unlock.ratelimit.v1"
    private let threshold = 5

    func canAttempt(now: Date = Date()) -> Bool {
        let state = loadState()
        return now >= state.cooldownUntil
    }

    func recordFailure(now: Date = Date()) {
        var state = loadState()
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= threshold {
            let exponent = min(state.consecutiveFailures - threshold, 4)
            let delay = min(TimeInterval(30 * (1 << exponent)), 300)
            state.cooldownUntil = now.addingTimeInterval(delay)
        }
        saveState(state)
    }

    func recordSuccess() {
        KeychainStore.remove(account: Self.account)
    }

    private func loadState() -> State {
        guard let data = KeychainStore.data(for: Self.account),
              let decoded = try? JSONDecoder().decode(State.self, from: data) else {
            return State()
        }
        return decoded
    }

    private func saveState(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? KeychainStore.setData(data, account: Self.account)
    }
}
