// OPUS — Bounded async helpers.
import CoreGraphics
import Foundation

/// Resumes a continuation exactly once (first caller wins).
private final class OnceResumer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ c: CheckedContinuation<T, Never>) { continuation = c }

    func resume(_ value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

/// Run `operation`, returning `fallback` if it has not finished within `seconds`.
/// Unlike a task group this does not wait for a non-cooperative operation to finish,
/// so a hung adapter can never stall a capture or restore.
public func withTimeout<T: Sendable>(_ seconds: Double, fallback: T,
                                     _ operation: @escaping @Sendable () async -> T) async -> T {
    await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
        let once = OnceResumer(continuation)
        let work = Task {
            let value = await operation()
            once.resume(value)
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            once.resume(fallback)
            work.cancel()
        }
    }
}

/// Whether the login session is locked (or showing the login window). While locked, Accessibility sees
/// no windows at all, so a capture would record an empty desk.
public enum ScreenLock {
    public static var isLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = info["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let onConsole = info["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return true }
        return false
    }
}
