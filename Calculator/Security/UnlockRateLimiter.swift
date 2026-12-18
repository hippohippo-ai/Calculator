import Foundation

/// Silent backoff for consecutive wrong gallery passwords. State lives in the Keychain so
/// force-quitting and relaunching the app does not reset the cooldown. A process-local
/// cache avoids a Keychain round-trip on every calculator `=` press; all access is
/// serialized with a lock. A transient Keychain read error is never cached, so it cannot
/// overwrite a persisted cooldown with a default state.
final class UnlockRateLimiter {
    private struct State: Codable {
        var consecutiveFailures: Int = 0
        var cooldownUntil: Date = .distantPast
    }

    private static let account = "vault.unlock.ratelimit.v1"
    private let threshold = 5
    private let stateLock = NSLock()
    private var cachedState: State?

    func canAttempt(now: Date = Date()) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let cachedState = cachedState {
            return now >= cachedState.cooldownUntil
        }
        guard let loaded = loadState() else { return true }
        cachedState = loaded
        return now >= loaded.cooldownUntil
    }

    func recordFailure(now: Date = Date()) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let existing: State
        if let cachedState = cachedState {
            existing = cachedState
        } else if let loaded = loadState() {
            existing = loaded
        } else {
            // Keychain temporarily unreadable: do not clobber a persisted cooldown.
            return
        }
        var state = existing
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= threshold {
            let exponent = min(state.consecutiveFailures - threshold, 4)
            let delay = min(TimeInterval(30 * (1 << exponent)), 300)
            state.cooldownUntil = now.addingTimeInterval(delay)
        }
        cachedState = state
        saveState(state)
    }

    func recordSuccess() {
        stateLock.lock()
        defer { stateLock.unlock() }
        cachedState = State()
        KeychainStore.remove(account: Self.account)
    }

    /// Returns `nil` only when the Keychain read failed for a reason other than an absent
    /// item, so the caller can retry instead of caching a default state.
    private func loadState() -> State? {
        do {
            guard let data = try KeychainStore.dataIfPresent(for: Self.account) else {
                return State()
            }
            return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
        } catch {
            return nil
        }
    }

    private func saveState(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? KeychainStore.setData(data, account: Self.account)
    }
}
