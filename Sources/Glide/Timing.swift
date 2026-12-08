import Foundation

/// Not thread-safe: use from one queue (or under one lock).
final class DelayedAction {
    private var work: DispatchWorkItem?
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) { self.queue = queue }

    var isPending: Bool { work != nil }

    /// The slot is cleared before `body` runs, so `body` may reschedule.
    func schedule(after delay: TimeInterval, _ body: @escaping () -> Void) {
        work?.cancel()
        var item: DispatchWorkItem?
        item = DispatchWorkItem { [weak self] in
            if let self, self.work === item { self.work = nil }
            body()
        }
        work = item
        queue.asyncAfter(deadline: .now() + delay, execute: item!)
    }

    func cancel() {
        work?.cancel()
        work = nil
    }
}

func makeRepeatingTimer(queue: DispatchQueue, interval: DispatchTimeInterval,
                        leeway: DispatchTimeInterval, startNow: Bool = true,
                        _ handler: @escaping () -> Void) -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: startNow ? .now() : .now() + interval, repeating: interval, leeway: leeway)
    t.setEventHandler(handler: handler)
    t.resume()
    return t
}
