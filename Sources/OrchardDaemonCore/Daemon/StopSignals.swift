import Foundation

#if canImport(Darwin)
import Darwin

/// Catches stop signals with no window in which a signal is lost.
///
/// Order of `install`: first a `kqueue` filter `EVFILT_SIGNAL` for each signal, registered synchronously
/// by `kevent`, then `SIG_IGN` for the default action. Before the filter exists, the default action still
/// applies, so an early signal ends the process. After it exists, the kernel records each signal,
/// "even if the signal has been marked as SIG_IGN" (man 2 kqueue). So a signal right after the start is never lost.
///
/// A `DispatchSource` for signals registers its filter later, on its queue. That gap lost a `SIGTERM`
/// about 5 ms after the start in 2 of 40 tries.
public final class StopSignals: @unchecked Sendable {
    private let queue: Int32
    private let numbers: [Int32]
    private let lock = NSLock()
    private var received: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    private init(queue: Int32, numbers: [Int32]) {
        self.queue = queue
        self.numbers = numbers
    }

    /// Registers the filters, then ignores the default action of each signal, then starts one thread that waits.
    /// Returns `nil` when the kernel refuses the `kqueue`; the default actions then stay as they were.
    public static func install(_ numbers: [Int32]) -> StopSignals? {
        let queue = kqueue()
        guard queue >= 0 else { return nil }
        _ = fcntl(queue, F_SETFD, FD_CLOEXEC)
        var changes = numbers.map { number in
            kevent(ident: UInt(number), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD | EV_ENABLE), fflags: 0, data: 0, udata: nil)
        }
        let registered = kevent(queue, &changes, Int32(changes.count), nil, 0, nil)
        guard registered == 0 else {
            close(queue)
            return nil
        }
        for number in numbers { signal(number, SIG_IGN) }
        let signals = StopSignals(queue: queue, numbers: numbers)
        let thread = Thread { signals.waitLoop() }
        thread.name = "orchard.signals"
        thread.start()
        return signals
    }

    /// The first stop signal. It returns at once when a signal came before the call.
    public func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let ready: Int32? = lock.withLock {
                if let received { return received }
                waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// Gives each signal back its default action. Only a test calls it; the daemon exits instead.
    public func restoreDefaults() {
        for number in numbers { signal(number, SIG_DFL) }
    }

    private func waitLoop() {
        var event = kevent()
        while true {
            let count = kevent(queue, nil, 0, &event, 1, nil)
            if count < 0 && errno == EINTR { continue }
            guard count == 1 else { return }
            let number = Int32(event.ident)
            let resume: [CheckedContinuation<Int32, Never>] = lock.withLock {
                guard received == nil else { return [] }
                received = number
                defer { waiters = [] }
                return waiters
            }
            for waiter in resume { waiter.resume(returning: number) }
        }
    }
}
#endif
