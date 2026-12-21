import Foundation

// Device lifetimes are owned by the recording. Each input has its own
// serialized driver, so a slow open/stop cannot stall the working device.
@MainActor final class AutomaticInputs {
    private final class Device {
        let input: Microphones.Input
        let driver: any MicrophoneSource
        var task: Task<Void, Never>?
        var retryAfter = 0.0
        init(_ input: Microphones.Input, _ driver: any MicrophoneSource) {
            self.input = input
            self.driver = driver
        }
    }

    private let inventory: () -> Microphones
    private let make: (Microphones.Input) -> any MicrophoneSource
    private let mute: (Microphones.Input) -> Bool
    private var devices = [String: Device]()
    private var available = [Microphones.Input]()
    private var connected = Set<String>()
    private var refreshedAt = -Double.infinity
    private var stopped = false
    private var shutdown = [Task<Void, Never>]()
    private var router: InputRouter?
    private(set) var current: Microphones.Input?
    private(set) var muted = false
    var busy: Bool { devices.values.contains { $0.task != nil } }

    init(inventory: @escaping () -> Microphones = Microphones.current,
         mute: @escaping (Microphones.Input) -> Bool = { $0.muted },
         make: @escaping (Microphones.Input) -> any MicrophoneSource = { _ in Microphone() }) {
        self.inventory = inventory
        self.mute = mute
        self.make = make
    }

    private func refresh() {
        let inputs = inventory()
        available = inputs.eligible
        // A headset can remain connected after the Mac selects a different input.
        connected = Set((available + inputs.attached).map(\.id))
    }

    func open(_ preferred: Microphones.Input, output: Track, mac: Track?,
              clock: @escaping @Sendable () -> Double) async throws {
        let router = InputRouter(output: output, selected: preferred.id, clock: clock)
        self.router = router
        refresh()
        for input in available {
            try Task.checkCancellation()
            let device = Device(input, make(input))
            let feed = output.queue.sync { router.attach(input) }
            do {
                try await device.driver.start(feed, input: input)
                try Task.checkCancellation()
                devices[input.id] = device
                current = input
                muted = mute(input)
                output.queue.sync {
                    mac?.comparison = router
                    router.update(muted ? [input.id] : [], connected: connected)
                }
                return
            } catch {
                output.queue.sync { router.detach(input.id) }
                await device.driver.stop()
                if mute(input) { break }
            }
        }
        // With a working Mac source, keep the requested session and retry
        // the initial route rather than losing the other side of the call.
        if let mac, preferred.local || preferred.bluetooth {
            current = preferred
            muted = mute(preferred)
            output.queue.sync {
                mac.comparison = router
                router.update(muted ? [preferred.id] : [], connected: connected)
            }
            return
        }
        throw Problem("No microphone could start. Check the input or choose a microphone.")
    }

    func begin(_ time: Double) {
        guard let router, let current else { return }
        router.output.queue.sync { router.begin(time, selected: current.id) }
    }

    func poll(at now: Double) {
        guard !stopped, let router else { return }
        let queue = router.output.queue
        if now - refreshedAt >= 1 || queue.sync(execute: { router.checkHeadset(at: now, since: refreshedAt) }) {
            refresh()
            refreshedAt = now
        }
        var mutedIDs = Set(available.filter(mute).map(\.id))
        if let current, !available.contains(where: { $0.id == current.id }), muted || mute(current) {
            mutedIDs.insert(current.id)
        }
        let selected = queue.sync {
            router.update(mutedIDs, connected: connected)
            router.drain(at: now)
            return router.selected
        }
        if let next = devices[selected]?.input { current = next }
        muted = mutedIDs.contains(selected)
        let permitted = available.filter { $0.id == selected || (!muted && !mutedIDs.contains($0.id)) }
        for (id, device) in devices where !permitted.contains(device.input) {
            guard device.task == nil else { continue }
            queue.sync { router.detach(id) }
            device.task = Task {
                await device.driver.stop()
                devices[id] = nil
            }
        }
        for input in permitted {
            let id = input.id
            if devices[id] == nil { devices[id] = Device(input, make(input)) }
            guard let device = devices[id], device.input == input, device.task == nil,
                  now >= device.retryAfter, queue.sync(execute: { router.stalled(id, at: now) }) else { continue }
            device.retryAfter = now + 3
            device.task = Task {
                defer { device.task = nil }
                guard !Task.isCancelled, let feed = queue.sync(execute: {
                    router.stalled(id, at: now) ? router.attach(input) : nil
                }) else { return }
                await device.driver.stop()
                guard !Task.isCancelled else { return }
                do {
                    try await device.driver.start(feed, input: input)
                } catch {
                    queue.sync { router.detach(id) }
                    await device.driver.stop()
                }
            }
        }
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        for device in devices.values {
            let pending = device.task
            pending?.cancel()
            // A slow spare must never delay releasing the working microphone.
            shutdown.append(Task {
                await pending?.value
                await device.driver.stop()
            })
        }
        if let router { router.output.queue.sync { router.finish() } }
    }

    func stop() async {
        finish()
        for task in shutdown { await task.value }
        shutdown.removeAll()
        devices.removeAll()
        router = nil
    }
}
