import Combine
import Foundation
import Metal
import UIKit

/// Mines Duino-Coin on the CPU (and burns the GPU at High) so the phone warms up and earns a little.
@MainActor
final class Heater: ObservableObject {
    enum Level: String, CaseIterable, Identifiable {
        case low = "Low", medium = "Medium", high = "High"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .low: "Mining on half the CPU cores"
            case .medium: "Mining on all CPU cores"
            case .high: "Mining on all CPU cores + GPU heat"
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var thermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var autoStopped = false
    @Published var level: Level = .medium {
        didSet { if isRunning && oldValue != level { stop(); start() } }
    }
    @Published var username = UserDefaults.standard.string(forKey: "username") ?? "" {
        didSet { UserDefaults.standard.set(username, forKey: "username") }
    }
    @Published var miningKey = UserDefaults.standard.string(forKey: "miningKey") ?? "" {
        didSet { UserDefaults.standard.set(miningKey, forKey: "miningKey") }
    }

    // Mining stats, copied from the worker threads once a second.
    @Published private(set) var hashrate: Double = 0
    @Published private(set) var accepted = 0
    @Published private(set) var rejected = 0
    @Published private(set) var status = ""
    @Published private(set) var balance: Double?

    private var threads: [Thread] = []
    private let gpu = GPUBurner()
    private let stats = MinerStats()
    private var ticker: Timer?
    private var balanceTask: Task<Void, Never>?

    var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }

    func toggle() { isRunning ? stop() : start() }

    func start() {
        guard !isRunning, !trimmedUsername.isEmpty else { return }
        refreshThermalState()
        // Safety: never start if iOS already says the phone is critically hot.
        guard thermalState != .critical else { autoStopped = true; return }
        autoStopped = false

        stats.reset()
        stats.setStatus("Connecting…")
        let config = MinerConfig(username: trimmedUsername,
                                 miningKey: miningKey.trimmingCharacters(in: .whitespaces))
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let cpuThreads = min(16, level == .low ? max(1, cores / 2) : cores)  // the pool allows 16
        for i in 0..<cpuThreads {
            let stats = stats
            let t = Thread { DuinoMiner.run(thread: i, config: config, stats: stats) }
            t.name = "miner-\(i)"
            t.qualityOfService = .userInitiated
            threads.append(t)
        }
        if level == .high, let gpu {
            let t = Thread { gpu.run() }
            t.name = "heater-gpu"
            t.qualityOfService = .userInitiated
            threads.append(t)
        }
        threads.forEach { $0.start() }

        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pullStats() }
        }
        balanceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshBalance(stopIfUnknown: true)
                try? await Task.sleep(for: .seconds(60))
            }
        }
        UIApplication.shared.isIdleTimerDisabled = true  // keep the screen on (also adds heat)
        isRunning = true
    }

    func stop() {
        threads.forEach { $0.cancel() }
        threads.removeAll()
        ticker?.invalidate(); ticker = nil
        balanceTask?.cancel(); balanceTask = nil
        UIApplication.shared.isIdleTimerDisabled = false
        isRunning = false
        hashrate = 0
    }

    func refreshThermalState() {
        thermalState = ProcessInfo.processInfo.thermalState
        // Safety: shut off automatically when iOS reports critical temperature.
        if isRunning && thermalState == .critical {
            stop()
            autoStopped = true
        }
    }

    private func pullStats() {
        let s = stats.snapshot()
        hashrate = s.hashrate
        accepted = s.accepted
        rejected = s.rejected
        status = s.status
    }

    /// Reads the wallet balance. Stops mining if the username doesn't exist, so no work is wasted.
    func refreshBalance(stopIfUnknown: Bool = false) async {
        let name = trimmedUsername
        guard !name.isEmpty,
              let path = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://server.duinocoin.com/users/\(path)"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        guard name == trimmedUsername else { return }
        if json["success"] as? Bool == true,
           let result = json["result"] as? [String: Any],
           let info = result["balance"] as? [String: Any],
           let value = info["balance"] as? Double {
            balance = value
        } else if json["success"] as? Bool == false {
            balance = nil
            if stopIfUnknown && isRunning {
                stop()
                status = "No Duino-Coin account named \"\(name)\""
            }
        }
    }
}

/// Busy-loop on the GPU: repeatedly runs a pointless trig-heavy compute shader.
nonisolated final class GPUBurner: @unchecked Sendable {
    private static let count = 1 << 18
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void burn(device float *out [[buffer(0)]], uint id [[thread_position_in_grid]]) {
        float x = float(id & 1023) * 0.001 + 1.0;
        float y = x + 0.5;
        for (int i = 0; i < 4096; i++) {
            x = fma(x, 0.9999f, 0.0001f) + sin(y) * 0.0001f;
            y = fma(y, 0.9999f, 0.0001f) + cos(x) * 0.0001f;
        }
        out[id] = x + y;
    }
    """

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let buffer: MTLBuffer

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: nil),
              let function = library.makeFunction(name: "burn"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let buffer = device.makeBuffer(length: Self.count * MemoryLayout<Float>.stride,
                                             options: .storageModePrivate)
        else { return nil }
        self.queue = queue
        self.pipeline = pipeline
        self.buffer = buffer
    }

    func run() {
        let grid = MTLSize(width: Self.count, height: 1, depth: 1)
        let group = MTLSize(width: pipeline.maxTotalThreadsPerThreadgroup, height: 1, depth: 1)
        while !Thread.current.isCancelled {
            autoreleasepool {
                guard let cmd = queue.makeCommandBuffer(),
                      let enc = cmd.makeComputeCommandEncoder() else { return }
                enc.setComputePipelineState(pipeline)
                enc.setBuffer(buffer, offset: 0, index: 0)
                enc.dispatchThreads(grid, threadsPerThreadgroup: group)
                enc.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()
            }
        }
    }
}
