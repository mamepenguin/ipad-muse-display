import Darwin
import Foundation

struct WakeWordStats {
    let available: Bool
    let enabled: Bool
    let avgMs: Double
    let lastMs: Double
    let peakScore: Float
    let detections: Int
    let memoryMB: Double
}

final class WakeWordRunner {
    var onWakeDetected: ((Float) -> Void)?

    private let queue = DispatchQueue(label: "muse.wakeword.runner", qos: .userInitiated)
    private var handle: OpaquePointer?
    private(set) var lastError: String = ""
    private var enabled = true
    private var avgMs: Double = 0
    private var lastMs: Double = 0
    private var maxScore: Float = 0
    private var detections = 0
    private var frameCount = 0

    init(sensitivity: Int = 1) {
        self.handle = muse_ww_create(Int32(sensitivity))
        if self.handle == nil, let cstr = muse_ww_last_error() {
            self.lastError = String(cString: cstr)
        }
    }

    deinit {
        if let h = handle {
            muse_ww_destroy(h)
        }
    }

    var isAvailable: Bool {
        return handle != nil
    }

    func setEnabled(_ value: Bool) {
        queue.async { [weak self] in
            self?.enabled = value
        }
    }

    func reset() {
        queue.async { [weak self] in
            guard let h = self?.handle else { return }
            _ = muse_ww_reset(h)
            self?.maxScore = 0
        }
    }

    func feed24kFrame(_ pcm: Data) {
        queue.async { [weak self] in
            guard let self = self, self.enabled, let h = self.handle else { return }
            let count = pcm.count / 2
            guard count > 0 else { return }

            let t0 = DispatchTime.now().uptimeNanoseconds
            var peak: Float = 0
            let fired = pcm.withUnsafeBytes { raw -> Bool in
                guard let ptr = raw.bindMemory(to: Int16.self).baseAddress else { return false }
                return muse_ww_feed_24k(h, ptr, count, &peak)
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0

            self.frameCount += 1
            self.lastMs = elapsedMs
            if self.frameCount == 1 {
                self.avgMs = elapsedMs
            } else {
                self.avgMs = self.avgMs * 0.92 + elapsedMs * 0.08
            }
            if peak > self.maxScore {
                self.maxScore = peak
            }
            if fired {
                self.detections += 1
                self.onWakeDetected?(peak)
            }
        }
    }

    func stats() -> WakeWordStats {
        var snapshot = WakeWordStats(
            available: handle != nil,
            enabled: false,
            avgMs: 0,
            lastMs: 0,
            peakScore: 0,
            detections: 0,
            memoryMB: Self.residentMemoryMB()
        )
        queue.sync {
            snapshot = WakeWordStats(
                available: self.handle != nil,
                enabled: self.enabled,
                avgMs: self.avgMs,
                lastMs: self.lastMs,
                peakScore: self.maxScore,
                detections: self.detections,
                memoryMB: Self.residentMemoryMB()
            )
        }
        return snapshot
    }

    static func residentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if kerr == KERN_SUCCESS {
            return Double(info.resident_size) / (1024.0 * 1024.0)
        }
        return 0
    }
}
