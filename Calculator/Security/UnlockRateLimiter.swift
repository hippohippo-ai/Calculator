import Foundation

/// Silent backoff for consecutive wrong gallery passwords. State lives in the Keychain so
/// force-quitting and relaunching the app does not reset the cooldown. A process-local
/// cache avoids a Keychain round-trip on every calculator `=` press; all access is
/// serialized with a lock. A transient Keychain read error is never cached, so it cannot
/// overwrite a persisted cooldown with a default state.
///
/// Cooldowns are additionally tracked with `ProcessInfo.systemUptime`, which is monotonic
/// while the device is running. Moving the system clock forward cannot skip an active
/// cooldown; a persisted cooldown left over from before a reboot is capped at 300 seconds.
final class UnlockRateLimiter {
    private struct State: Codable {
        var consecutiveFailures: Int = 0
        var cooldownUntil: Date = .distantPast
    }

    private let account: String
    private let threshold = 5
    private let stateLock = NSLock()
    private var cachedState: State?
    /// Monotonic deadline for the current cooldown; 0 when no cooldown is active.
    private var monotonicCooldownUntil: TimeInterval = 0

    init(account: String = "vault.unlock.ratelimit.v1") {
        self.account = account
    }

    func canAttempt(
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if monotonicCooldownUntil > 0 {
            return uptime >= monotonicCooldownUntil
        }
        let state: State
        if let cachedState = cachedState {
            state = cachedState
        } else if let loaded = loadState() {
            cachedState = loaded
            state = loaded
        } else {
            return true
        }
        let remaining = state.cooldownUntil.timeIntervalSince(now)
        guard remaining > 0 else { return true }
        // A persisted cooldown (for example after a relaunch) is re-anchored to the
        // monotonic clock so changing the date cannot bypass it. Cap it because uptime
        // resets on reboot.
        monotonicCooldownUntil = uptime + min(remaining, 300)
        return false
    }

    func recordFailure(
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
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
            monotonicCooldownUntil = uptime + delay
        }
        cachedState = state
        saveState(state)
    }

    func recordSuccess() {
        stateLock.lock()
        defer { stateLock.unlock() }
        cachedState = State()
        monotonicCooldownUntil = 0
        KeychainStore.remove(account: account)
    }

    /// Returns `nil` only when the Keychain read failed for a reason other than an absent
    /// item, so the caller can retry instead of caching a default state.
    private func loadState() -> State? {
        do {
            guard let data = try KeychainStore.dataIfPresent(for: account) else {
                return State()
            }
            return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
        } catch {
            return nil
        }
    }

    private func saveState(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? KeychainStore.setData(data, account: account)
    }
}
