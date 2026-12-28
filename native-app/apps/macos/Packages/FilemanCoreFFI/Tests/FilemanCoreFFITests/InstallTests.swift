@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseInstall(core: LiveFilemanCore, root: URL, android: RemoteConnection, port: UInt16) async throws {
    guard let fixture = ProcessInfo.processInfo.environment["FILEMAN_TEST_APK_ROOT"] else { return }
    let device = URL(fileURLWithPath: fixture)
    let fm = FileManager.default
    let dual = device.appending(path: "dual")
    try Data().write(to: dual, options: .withoutOverwriting)
    defer { try? fm.removeItem(at: dual) }
    let targets = try await core.androidDevices(port: port)
    #expect(targets.filter(\.authorized).map(\.id) == ["test123", "other"])
    #expect(targets.filter { !$0.authorized }.map(\.id) == ["locked"])
    let local = root.appending(path: "Installer tests")
    try fm.createDirectory(at: local, withIntermediateDirectories: false)
    func package(_ name: String) throws -> String {
        let file = local.appending(path: name + ".apk")
        try Data(name.utf8).write(to: file)
        return file.path
    }
    let paths = try ["first", "once", "last"].map(package)
    for target in ["absent", "lost", "locked"] {
        await #expect(throws: CoreError.self) {
            try await core.installAPK(source: "local", serial: target, port: port, paths: paths)
        }
    }
    await #expect(throws: CoreError.self) {
        try await core.installAPK(source: "local", serial: "android:other", port: port, paths: paths)
    }
    let tasks = await core.currentTasks()
    let partial = try #require(tasks.first { $0.sourcePaths == paths })
    #expect(partial.status == .failed)
    #expect(partial.progress.items.map(\.status) == ["completed", "failed", "completed"])
    #expect(partial.progress.items[1].error == "INSTALL_FAILED_INSUFFICIENT_STORAGE")
    #expect(core.canRetry(partial.id))
    let retried = try await core.retry(partial.id)
    #expect(retried.task.sourcePaths == [paths[1]])
    #expect(try String(contentsOf: device.appending(path: "other/installed"), encoding: .utf8) == "first\nonce\nlast\nonce\n")
    #expect(!fm.fileExists(atPath: device.appending(path: "installed").path))
    let name = "/sdcard/应用 ' one;$.APK"
    let phone = device.appending(path: String(name.dropFirst()))
    try Data("phone".utf8).write(to: phone)
    defer { try? fm.removeItem(at: phone) }
    await #expect(throws: CoreError.self) {
        try await core.installAPK(source: android.id, serial: "other", port: port, paths: [name])
    }
    _ = try await core.installAPK(source: android.id, serial: "test123", port: port, paths: [name])
    #expect(try Data(contentsOf: phone) == Data("phone".utf8))
    let mixed = [try package("broken"), paths[0]]
    await #expect(throws: CoreError.self) {
        try await core.installAPK(source: "local", serial: "test123", port: port, paths: mixed)
    }
    let large = local.appending(path: "cancel.apk")
    try Data(repeating: 7, count: 16 * 1024 * 1024).write(to: large)
    let transfer = Task {
        try await core.installAPK(source: "local", serial: "test123", port: port, paths: [large.path, paths[2]])
    }
    var observed = false
    for _ in 0..<250 {
        if let job = await core.currentTasks().first(where: { $0.sourcePaths.first == large.path }),
           let pct = job.progress.currentPercent, pct > 0 && pct < 100 {
            core.cancelTask(job.id)
            observed = true
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(observed)
    await #expect(throws: CoreError.cancelled) { try await transfer.value }
    #expect(try String(contentsOf: device.appending(path: "installed"), encoding: .utf8) == "phone\nbroken\nfirst\n")
    let waiting = try package("waiting")
    let installing = Task {
        try await core.installAPK(source: "local", serial: "test123", port: port, paths: [waiting])
    }
    let marker = device.appending(path: "pm-started")
    for _ in 0..<150 {
        if fm.fileExists(atPath: marker.path) { break }
        try await Task.sleep(for: .milliseconds(15))
    }
    let pending = await core.currentTasks()
    let job = try #require(pending.first { $0.sourcePaths == [waiting] })
    #expect(job.progress.currentPercent == 100)
    core.cancelTask(job.id)
    let installed = try await installing.value
    #expect(installed.task.status == .completed)
    #expect(!core.canRetry(job.id))
    for folder in ["data/local/tmp", "other/data/local/tmp"] {
        #expect(try fm.contentsOfDirectory(atPath: device.appending(path: folder).path).isEmpty)
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: paths[0])) == Data("first".utf8))
    print("FILEMAN_INSTALL_PASS exact-target unauthorized local phone failure retry progress cancel pm-completion cleanup")
}

func exerciseHAP(core: LiveFilemanCore, root: URL, phone: RemoteConnection, fixture: URL, media: String) async throws {
    let fm = FileManager.default
    let base = root.appending(path: "HAP Tests")
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    let target = "USB-HDC"
    let log = fixture.appending(path: "hap-installed")
    let local = try ["第一 ' $;.HAP", "once.hap", "last.hap", "waiting.hap"].map { name in
        let file = base.appending(path: name)
        try Data(file.deletingPathExtension().lastPathComponent.utf8).write(to: file)
        return file.path
    }
    let paths = Array(local.prefix(3))
    let name = media + "/包 ' one;$|.hap"
    let src = fixture.appending(path: "ohos" + name)
    try Data("phone".utf8).write(to: src)
    defer { try? fm.removeItem(at: src) }
    let link = base.appending(path: "link.hap")
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: paths[0])
    for invalid in [[link.path], paths + ["bad.apk"], [paths[0], paths[0]]] {
        await #expect(throws: CoreError.self) {
            try await core.installHAP(source: "local", target: target, paths: invalid)
        }
    }
    await #expect(throws: CoreError.self) {
        try await core.installHAP(source: "local", target: "missing", paths: paths)
    }
    await #expect(throws: CoreError.self) {
        try await core.installHAP(source: phone.id, target: "127.0.0.1:7100", paths: [name])
    }
    #expect(!fm.fileExists(atPath: log.path))
    let result = try await core.installHAP(source: phone.id, target: target, paths: [name])
    #expect(result.task.status == .completed)
    #expect(result.task.targetDeviceId == "ohos:USB-HDC")
    #expect(try Data(contentsOf: src) == Data("phone".utf8))
    await #expect(throws: CoreError.self) {
        try await core.installHAP(source: "local", target: "ohos:" + target, paths: paths)
    }
    let jobs = await core.currentTasks()
    let job = try #require(jobs.first { $0.sourcePaths == paths })
    #expect(job.progress.items.map(\.status) == ["completed", "failed", "completed"])
    #expect(job.progress.items[1].error?.contains("9568322") == true)
    let retry = try await core.retry(job.id)
    #expect(retry.task.sourcePaths == [paths[1]])
    let batch = Task {
        try await core.installHAP(source: "local", target: target, paths: [local[3], local[2]])
    }
    let marker = fixture.appending(path: "hap-waiting")
    for _ in 0..<200 {
        if fm.fileExists(atPath: marker.path) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let running = await core.currentTasks()
    let task = try #require(running.first { $0.sourcePaths.first == local[3] })
    core.cancelTask(task.id)
    await #expect(throws: CoreError.cancelled) { try await batch.value }
    #expect(try String(contentsOf: log, encoding: .utf8) ==
        "remote phone\nlocal 第一 ' $;\nlocal once\nlocal last\nlocal once\nlocal waiting\n")
    print("FILEMAN_HAP_PASS local phone target offline quoting symlink failure retry cancel")
}
