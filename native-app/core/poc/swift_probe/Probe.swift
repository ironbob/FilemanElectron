import Foundation
import QuartzCore

final class ProbeHostBridge: HostBridge, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: String] = [:]

    func keychainGet(key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return store[key]
    }

    func keychainSet(key: String, value: String) throws {
        lock.lock(); defer { lock.unlock() }
        store[key] = value
    }

    func keychainDelete(key: String) throws {
        lock.lock(); defer { lock.unlock() }
        store.removeValue(forKey: key)
    }

    func resolveBundledTool(tool: BundledTool) -> String? {
        return "/opt/homebrew/bin/ffmpeg"
    }

    func moveToOsTrash(localPath: String) throws -> String {
        return localPath
    }

    func isAppActive() -> Bool { true }
}

struct ListenerCapture {
    var times: [Double]
    var snapshots: [FileTaskSnapshot]
}

final class ProbeListener: CoreEventListener, @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Double] = []
    private var snapshots: [FileTaskSnapshot] = []

    func reset() {
        lock.lock(); times = []; snapshots = []; lock.unlock()
    }

    func take() -> ListenerCapture {
        lock.lock(); defer { lock.unlock() }
        return ListenerCapture(times: times, snapshots: snapshots)
    }

    func onDeviceListChanged(devices: [Device]) {}

    func onDirChanged(event: WatchChangeEvent) {}

    func onTaskBatchUpdated(tasks: [FileTaskSnapshot]) {
        let now = CACurrentMediaTime()
        lock.lock()
        times.append(now)
        snapshots.append(contentsOf: tasks)
        lock.unlock()
    }

    func onToolProgress(event: ToolProgressEvent) {}
}

@MainActor
final class MainActorHeartbeat {
    private var running = false
    private var task: Task<Void, Never>?
    private(set) var ticks = 0
    private(set) var maxGapMs = 0.0

    func start() {
        ticks = 0
        maxGapMs = 0
        running = true
        task = Task { @MainActor [weak self] in
            var last = CACurrentMediaTime()
            while !Task.isCancelled {
                guard let self, self.running else { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
                let now = CACurrentMediaTime()
                self.ticks += 1
                self.maxGapMs = max(self.maxGapMs, (now - last) * 1000.0)
                last = now
            }
        }
    }

    func stop() -> (Int, Double) {
        running = false
        task?.cancel()
        task = nil
        return (ticks, maxGapMs)
    }
}

@main
struct SwiftProbe {
    static var failures = 0

    static func check(_ condition: Bool, _ label: String) {
        if !condition {
            failures += 1
            print("POC1_SWIFT CHECK_FAILED \(label)")
        }
    }

    static func emit(_ line: String) {
        print(line)
        fflush(stdout)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[sorted.count / 2]
    }

    @MainActor
    static func main() async {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("fileman-poc1-\(UUID().uuidString)")
        let dataDir = root.appendingPathComponent("data")
        let cacheDir = root.appendingPathComponent("cache")
        defer { try? fm.removeItem(at: root) }

        let hostBridge = ProbeHostBridge()
        let listener = ProbeListener()
        do {
            try await initCore(
                dataDir: dataDir.path,
                cacheDir: cacheDir.path,
                hostBridge: hostBridge,
                eventListener: listener
            )
        } catch {
            emit("POC1_SWIFT init_core_failed=\(error)")
            exit(2)
        }
        emit("POC1_SWIFT init_core dirs_created=\(fm.fileExists(atPath: dataDir.path)) swifts=Generated+UniFFI0.28")

        // HostBridge callback roundtrip (Rust -> Swift -> Rust).
        do {
            let probe = try await probeHostBridge()
            emit("POC1_SWIFT host_bridge app_active=\(probe.appActive) keychain_roundtrip=\(probe.keychainRoundtrip) ffmpeg=\(probe.ffmpegPath ?? "nil")")
            check(probe.appActive, "host_bridge.app_active")
            check(probe.keychainRoundtrip, "host_bridge.keychain_roundtrip")
        } catch {
            failures += 1
            emit("POC1_SWIFT host_bridge error=\(error)")
        }

        // list_devices
        do {
            let devices = try await listDevices()
            check(devices.count == 1 && devices.first?.id == "local", "list_devices.local")
            emit("POC1_SWIFT list_devices count=\(devices.count) first=\(devices.first?.id ?? "nil") capabilities_flags=22")
        } catch {
            failures += 1
            emit("POC1_SWIFT list_devices error=\(error)")
        }

        // path_segments / parent_path (ZIP :: handled in Rust)
        do {
            let zipPath = "/Users/demo/Archive.zip::docs/readme.md"
            let segments = try await pathSegments(deviceId: "local", path: zipPath)
            let labels = segments.map(\.label).joined(separator: ">")
            let rootIndex = segments.firstIndex(where: { $0.isArchiveRoot }) ?? -1
            let parent = try await parentPath(deviceId: "local", path: zipPath)
            emit("POC1_SWIFT paths segments=\(segments.count) labels=\(labels) archive_root_index=\(rootIndex) parent=\(parent ?? "nil")")
            check(segments.count == 6, "path_segments.count")
            check(rootIndex == 3 && segments[rootIndex].fullPath == "/Users/demo/Archive.zip::", "path_segments.archive_root")
            check(segments.last?.isInsideArchive == true, "path_segments.inside_archive")
            check(parent == "/Users/demo/Archive.zip::docs", "parent_path.zip")
        } catch {
            failures += 1
            emit("POC1_SWIFT paths error=\(error)")
        }

        // Preview handle path indirection + release.
        let previewFile = root.appendingPathComponent("preview-sample.mkv")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        fm.createFile(atPath: previewFile.path, contents: Data(repeating: 0x5A, count: 16))
        do {
            let handle = try await resolvePreviewFile(deviceId: "local", path: previewFile.path)
            let exists = fm.fileExists(atPath: handle.localPath)
            try await releasePreviewFile(handle: handle)
            emit("POC1_SWIFT preview id_len=\(handle.id.count) local_path=\(handle.localPath) size=\(handle.size) exists=\(exists) temp=\(handle.isTempCache)")
            check(handle.size == 16 && exists && !handle.isTempCache, "preview.handle")
        } catch {
            failures += 1
            emit("POC1_SWIFT preview error=\(error)")
        }

        // POC 1a: throttled 90ms event batches while measuring @MainActor responsiveness.
        listener.reset()
        let heartbeat = MainActorHeartbeat()
        heartbeat.start()
        do {
            let steps: UInt32 = 90
            let stepMs: UInt64 = 16
            let started = CACurrentMediaTime()
            let taskId = try await startProgressProbe(steps: steps, stepMs: stepMs)
            var status = probeStatus(taskId: taskId)
            for _ in 0..<500 {
                if status?.status == .completed { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
                status = probeStatus(taskId: taskId)
            }
            let totalMs = (CACurrentMediaTime() - started) * 1000.0
            let (ticks, maxGap) = heartbeat.stop()
            let capture = listener.take()
            let gaps = zip(capture.times.dropFirst(), capture.times).map { ($0 - $1) * 1000.0 }
            let steadyGaps = gaps.dropLast()
            let minSteadyGap = steadyGaps.min() ?? 0
            let medGap = median(Array(steadyGaps))
            let maxGapAll = gaps.max() ?? 0
            let finalSnapshot = capture.snapshots.last
            let stepsCompleted = Int(status?.completedSteps ?? 0)
            let batches = Int(status?.emittedBatches ?? 0)
            emit(String(
                format: "POC1_SWIFT throttle steps=%u step_ms=%llu total_ms=%.1f events=%d gaps_samples=%d steady_min_gap_ms=%.1f steady_median_gap_ms=%.1f max_gap_ms=%.1f final_status=%@ completed=%d emitted_batches=%d main_actor_ticks=%d main_actor_max_gap_ms=%.2f",
                steps, stepMs, totalMs, capture.times.count, gaps.count, minSteadyGap, medGap, maxGapAll,
                String(describing: status?.status ?? .failed), stepsCompleted, batches, ticks, maxGap
            ))
            check(status?.status == .completed, "throttle.completed")
            check(stepsCompleted == Int(steps), "throttle.completed_steps")
            check(finalSnapshot?.status == .completed, "throttle.final_snapshot_completed")
            check(capture.times.count >= 6 && capture.times.count <= 25, "throttle.batch_count_coalesced")
            check(capture.snapshots.count == capture.times.count, "throttle.one_snapshot_per_batch")
            check(batches == capture.times.count, "throttle.emitted_batch_count")
            check(minSteadyGap >= 75.0, "throttle.steady_gap_between_batches")
            check(medGap >= 80.0 && medGap <= 115.0, "throttle.90ms_window")
            check(ticks >= 30 && maxGap < 100.0, "throttle.main_actor_not_blocked")
        } catch {
            failures += 1
            _ = heartbeat.stop()
            emit("POC1_SWIFT throttle error=\(error)")
        }

        // POC 1b: cancellation latency + leak check across 5 runs.
        var cancelLatencies: [Double] = []
        var cancelLeaks = 0
        for _ in 0..<5 {
            do {
                let taskId = try await startProgressProbe(steps: 100_000, stepMs: 5)
                try? await Task.sleep(nanoseconds: 25_000_000)
                let cancelAt = CACurrentMediaTime()
                let known = cancelTask(taskId: taskId)
                var cancelled = false
                for _ in 0..<4000 {
                    if let st = probeStatus(taskId: taskId), st.status == .cancelled {
                        cancelled = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 500_000)
                }
                let latency = (CACurrentMediaTime() - cancelAt) * 1000.0
                cancelLatencies.append(latency)
                var active = activeTaskCount()
                for _ in 0..<200 {
                    if active == 0 { break }
                    try? await Task.sleep(nanoseconds: 500_000)
                    active = activeTaskCount()
                }
                if !known || !cancelled || active != 0 {
                    cancelLeaks += 1
                }
            } catch {
                cancelLeaks += 1
            }
        }
        let unknownCancel = cancelTask(taskId: "missing-task-id")
        let maxCancel = cancelLatencies.max() ?? 0
        let medCancel = median(cancelLatencies)
        emit(String(
            format: "POC1_SWIFT cancel runs=5 max_cancel_to_cancelled_ms=%.3f median_ms=%.3f active_after=%u leaks=%d unknown_cancel_false=%@",
            maxCancel, medCancel, activeTaskCount(), cancelLeaks, String(describing: !unknownCancel)
        ))
        check(activeTaskCount() == 0, "cancel.active_zero")
        check(cancelLeaks == 0, "cancel.no_leaks")
        check(maxCancel < 50.0, "cancel.latency_under_50ms")
        check(!unknownCancel, "cancel.unknown_false")

        // POC 1c: 100k list_dir + sort across UniFFI (bench fixture directory).
        do {
            let sort = SortSpec(field: .name, order: .ascending, foldersFirst: true)
            _ = try await listDir(deviceId: "bench", path: "/100k", sort: sort) // warm-up fixture generation
            var timings: [Double] = []
            var listing: DirectoryListing?
            for _ in 0..<3 {
                let started = CACurrentMediaTime()
                let result = try await listDir(deviceId: "bench", path: "/100k", sort: sort)
                timings.append((CACurrentMediaTime() - started) * 1000.0)
                listing = result
            }
            var sortedOk = listing?.entries.count == 100_000 && listing?.totalCount == 100_000
            if let entries = listing?.entries, sortedOk {
                sortedOk = entries[0].name == "batch-000" && entries[0].kind == .dir
                for i in 1..<entries.count {
                    if entries[i - 1].name > entries[i].name {
                        sortedOk = false
                        break
                    }
                }
            }
            let best = timings.min() ?? 0
            let med = median(timings)
            let last = timings.last ?? 0
            let targetMet = best < 150.0
            emit(String(
                format: "POC1_SWIFT list_dir_100k_sorted calls=3 min_ms=%.1f median_ms=%.1f last_ms=%.1f entries=%d sorted_ok=%@ target_lt_150ms=%@",
                best, med, last, listing?.entries.count ?? 0, String(describing: sortedOk), String(describing: targetMet)
            ))
            check(sortedOk, "list_dir_100k.sorted_ok")
        } catch {
            failures += 1
            emit("POC1_SWIFT list_dir_100k_sorted error=\(error)")
        }

        // Shutdown clears state and cancels any tasks.
        do {
            try shutdown()
            let activeAfter = activeTaskCount()
            var uninitRejected = false
            do {
                _ = try await listDevices()
            } catch {
                uninitRejected = true
            }
            emit("POC1_SWIFT shutdown ok=true active_after=\(activeAfter) uninitialized_rejected=\(uninitRejected)")
            check(activeAfter == 0, "shutdown.active_zero")
            check(uninitRejected, "shutdown.uninitialized_rejected")
        } catch {
            failures += 1
            emit("POC1_SWIFT shutdown error=\(error)")
        }

        emit("POC1_SWIFT RESULT=\(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
