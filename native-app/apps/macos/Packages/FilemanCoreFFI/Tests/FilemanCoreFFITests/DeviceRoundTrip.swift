@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseDevices(core: LiveFilemanCore, root: URL) async throws {
    let env = ProcessInfo.processInfo.environment
    let secret = "fixture-s3cret"
    let web = try #require(env["FILEMAN_TEST_DAV"])
    let port = try #require(env["FILEMAN_TEST_SFTP"].flatMap(UInt16.init))
    let adb = try #require(env["FILEMAN_TEST_ADB"].flatMap(UInt16.init))
    let host = "127.0.0.1"
    let fingerprint = try await core.fingerprint(host: host, port: port)
    #expect(fingerprint == env["FILEMAN_TEST_HOST_KEY"])
    let ssh = RemoteConnection(type: .ssh, name: "SSH", config: .init(host: host, port: port, username: "tester",
                                                                    rootPath: "/home"), fingerprint: fingerprint)
    var wrongKey = ssh
    wrongKey.fingerprint = "SHA256:incorrect"
    await #expect(throws: CoreError.self) { try await core.saveConnection(wrongKey, password: secret) }
    #expect(try await core.connections().isEmpty)
    try await core.saveConnection(ssh, password: secret)
    let dav = RemoteConnection(type: .webdav, name: "WebDAV", config: .init(username: "tester", url: web + "/dav"))
    try await core.saveConnection(dav, password: secret)
    await #expect(throws: CoreError.self) { try await core.saveConnection(dav, password: "bad") }
    let targets = try await core.androidDevices(port: adb)
    #expect(targets.filter(\.authorized).map(\.id) == ["test123"])
    let android = RemoteConnection(type: .android, name: "Android", config: .init(host: "test123", port: adb, rootPath: "/sdcard"))
    var restricted = android
    restricted.config.rootPath = "/system"
    do {
        try await core.saveConnection(restricted)
        Issue.record("Android system directory allowed")
    } catch CoreError.permissionDenied { }
    var locked = android
    locked.config.host = "locked"
    do {
        try await core.saveConnection(locked)
        Issue.record("Unauthorized device connected")
    } catch CoreError.pairingRequired { }
    try await core.saveConnection(android)
    try await exerciseInstall(core: core, root: root, android: android, port: adb)
    let boot = try await core.workspace()
    #expect(boot.devices.filter { $0.status == .connected }.count == 4)
    #expect(boot.sections.last?.entries.count == 3)
    for file in try FileManager.default.contentsOfDirectory(at: root.appending(path: "data"), includingPropertiesForKeys: nil) {
        #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil)
    }
    let folder = root.appending(path: "source")
    let download = root.appending(path: "download")
    for dir in [folder, download] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
    let name = "data ' 文本 #+%.txt"
    let payload = Data((0..<1_048_643).map { UInt8(truncatingIfNeeded: $0) })
    try payload.write(to: folder.appending(path: name))
    let upload = try await core.perform(.init(.copy, targetDeviceID: dav.id, paths: [folder.path], destination: "/"))
    #expect(upload.task.progress.bytesTransferred == UInt64(payload.count))
    #expect(upload.task.targetDeviceId == dav.id)
    let copy = try await core.perform(.init(.copy, deviceID: dav.id, targetDeviceID: ssh.id, paths: ["/source"], destination: "/home"))
    #expect(copy.destinations == ["/home/source"])
    let sshFile = "/home/source/" + name
    #expect(try await core.parentPath(deviceId: ssh.id, path: "/home") == nil)
    let segments = try await core.pathSegments(deviceId: ssh.id, path: "/home/source")
    #expect(segments.map(\.fullPath) == ["/home", "/home/source"])
    await #expect(throws: CoreError.self) {
        try await core.listDirectory(deviceId: ssh.id, path: "/home/..", sort: .init(), query: nil)
    }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.delete, deviceID: ssh.id, paths: ["/home"])) }
    _ = try await core.perform(.init(.copy, deviceID: ssh.id, targetDeviceID: android.id, paths: [sshFile], destination: "/sdcard"))
    let phoneFile = "/sdcard/" + name
    _ = try await core.perform(.init(.copy, deviceID: android.id, targetDeviceID: "local", paths: [phoneFile], destination: download.path))
    #expect(try Data(contentsOf: download.appending(path: name)) == payload)
    let harmony = try await exerciseHarmony(core: core, root: root, source: android, file: phoneFile)
    let media = try #require(harmony.config.rootPath)
    let ios = try await exerciseIOS(core: core, root: root, adb: adb, ssh: ssh, payload: payload, name: name)
    try await exerciseConflicts(core, root: root, devices: [(android, "/sdcard"), (ios, "/"), (harmony, media)])
    var previews = [(ios, "/source/" + name), (dav, "/source/" + name), (ssh, sshFile), (android, phoneFile), (harmony, media + "/" + name)]
    var devices = [ssh, android, dav, harmony, ios]
    if let smbPort = env["FILEMAN_TEST_SMB"].flatMap(UInt16.init) {
        let username = try #require(env["FILEMAN_TEST_SMB_USER"])
        let smb = RemoteConnection(type: .smb, name: "SMB", config: .init(host: host, port: smbPort,
            username: username, rootPath: "/", share: "fixture", domain: "WORKGROUP"))
        try await core.saveConnection(smb, password: secret)
        await #expect(throws: CoreError.self) { try await core.saveConnection(smb, password: "wrong") }
        let saved = try #require(try await core.connections().first { $0.id == smb.id })
        #expect(saved.config.domain == "WORKGROUP" && saved.config.share == "fixture")
        for file in try FileManager.default.contentsOfDirectory(at: root.appending(path: "data"), includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil)
        }
        _ = try await core.perform(.init(.copy, deviceID: ssh.id, targetDeviceID: smb.id, paths: ["/home/source"], destination: "/"))
        let same = try await core.perform(.init(.copy, deviceID: smb.id, paths: ["/source"], destination: "/"))
        #expect(same.destinations == ["/source 2"])
        _ = try await core.perform(.init(.move, deviceID: smb.id, targetDeviceID: dav.id, paths: ["/source 2"], destination: "/"))
        let listed = try await core.listDirectory(deviceId: smb.id, path: "/", sort: .init(), query: nil, showHidden: true)
        #expect(listed.entries.map(\.name) == ["source"])
        let cancelled = Task {
            try await core.perform(.init(.copy, deviceID: dav.id, targetDeviceID: smb.id, paths: ["/slow.bin"], destination: "/"))
        }
        for _ in 0..<150 {
            if let task = await core.currentTasks().first(where: {
                $0.targetDeviceId == smb.id && $0.status == .running && $0.progress.bytesTransferred > 0
            }) {
                core.cancelTask(task.id)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        await #expect(throws: CoreError.cancelled) { try await cancelled.value }
        let afterCancel = try await core.listDirectory(deviceId: smb.id, path: "/", sort: .init(), query: nil, showHidden: true)
        #expect(afterCancel.entries.map(\.name) == ["source"])
        _ = try await core.perform(.init(.copy, deviceID: ios.id, targetDeviceID: smb.id, paths: ["/source/" + name], destination: "/"))
        _ = try await core.perform(.init(.move, deviceID: smb.id, targetDeviceID: ios.id, paths: ["/" + name], destination: "/"))
        let phoneHandle = try await core.resolvePreviewFile(deviceId: ios.id, path: "/" + name)
        #expect(try Data(contentsOf: phoneHandle.localPath) == payload)
        await core.releasePreviewFile(phoneHandle)
        _ = try await core.perform(.init(.delete, deviceID: ios.id, paths: ["/" + name]))
        var scoped = smb
        scoped.config.rootPath = "/source"
        try await core.saveConnection(scoped, password: secret)
        #expect(try await core.parentPath(deviceId: scoped.id, path: "/source") == nil)
        for forbidden in ["/", "/source/..", "/source/..\\external", "/source/x:stream"] {
            await #expect(throws: CoreError.self) {
                try await core.listDirectory(deviceId: scoped.id, path: forbidden, sort: .init(), query: nil)
            }
        }
        await #expect(throws: CoreError.self) {
            try await core.perform(.init(.delete, deviceID: scoped.id, paths: ["/source"]))
        }
        previews.append((scoped, "/source/" + name))
        devices.append(scoped)
    }
    await #expect(throws: CoreError.self) {
        try await core.beginTool().duplicates(in: .init(deviceID: ios.id, path: "/source"))
    }
    let searchFile = root.appending(path: "grep ' 例.ts")
    try Data("first\n😀 VerifySearch\nlast".utf8).write(to: searchFile)
    let localSource = ToolFile(path: folder.appending(path: name).path)
    for (device, path) in previews {
        let remote = ToolFile(deviceID: device.id, path: path)
        let inspection = try core.beginTool()
        let part = try await inspection.readChunk(file: remote, size: UInt64(payload.count), offset: 65_533)
        #expect(part.data == payload[65_533..<327_677])
        let end = try await inspection.readChunk(file: remote, size: UInt64(payload.count),
                                                  offset: UInt64(payload.count - 9), modified: part.modified)
        #expect(end.data == payload.suffix(9))
        let usage = try await inspection.analyzeSpace(in: .init(deviceID: device.id, path: (path as NSString).deletingLastPathComponent))
        #expect(usage.entries.contains { $0.path == path && $0.usage.bytes == payload.count })
        print("FILEMAN_INSPECT_DEVICE_PASS " + device.name)
        let paired = try await inspection.compareLevel(left: .init(path: folder.path),
            right: .init(deviceID: device.id, path: (path as NSString).deletingLastPathComponent), caseSensitive: true)
        let pair = try #require(paired.first { $0.right?.file == remote })
        let first = try #require(pair.left)
        let second = try #require(pair.right)
        #expect(first.file == localSource && second.file == remote)
        #expect(try await inspection.verifyPair(first, second))
        print("FILEMAN_COMPARE_DEVICE_PASS " + device.name)
        let parent = (path as NSString).deletingLastPathComponent
        let upload = try await core.perform(.init(.copy, targetDeviceID: device.id, paths: [searchFile.path],
                                                      destination: parent))

        let logHandle = try await core.resolvePreviewFile(deviceId: device.id, path: #require(upload.destinations.first))
        let log = try await LogAnalysis.open(logHandle.localPath)
        await core.releasePreviewFile(logHandle)
        let filtered = try await log.filter("co(verifysearch)")
        #expect(try await filtered.output() == "2\t😀 VerifySearch\n")
        print("FILEMAN_LOG_DEVICE_PASS " + device.name)
        if device.type == .ios {
            do {
                _ = try await core.beginTool().checksums([remote])
                Issue.record("iOS checksums must stay unavailable")
            } catch CoreError.unsupportedCapability { }
            await #expect(throws: CoreError.self) {
                try await collectSearch(core.beginTool(), root: .init(deviceID: device.id, path: "/source"),
                                        query: .init(pattern: "test"))
            }
        } else {
            var query = ContentQuery(pattern: "verifysearch")
            query.include = "*.ts"
            let (hits, report) = try await collectSearch(core.beginTool(), root: .init(deviceID: device.id, path: parent),
                                                        query: query)
            #expect(!report.usedRipgrep && hits.count == 1 && hits.first?.line == 2 && hits.first?.column == 4)
            #expect(hits.first?.path == upload.destinations.first)
            print("FILEMAN_GREP_DEVICE_PASS " + device.name)
            let pair = try await core.beginTool().checksums([localSource, remote])
            #expect(pair.count == 2 && pair[0] == pair[1])
        }
        _ = try await core.perform(.init(.delete, deviceID: device.id, paths: upload.destinations))
        if device.type != .ios && device.type != .webdav {
            let parent = (path as NSString).deletingLastPathComponent
            let directory = (parent as NSString).appendingPathComponent("duplicate-check")
            _ = try await core.perform(.init(.mkdir, deviceID: device.id, destination: parent, name: "duplicate-check"))
            for _ in 0..<2 {
                _ = try await core.perform(.init(.copy, deviceID: device.id, paths: [path], destination: directory))
            }
            let scan = try await core.beginTool().duplicates(in: .init(deviceID: device.id, path: directory))
            #expect(scan.totalGroups == 1 && scan.skipped == 0 && scan.redundantBytes == UInt64(payload.count))
            let group = try #require(scan.groups.first)
            let old = try #require(group.files.last)
            let retained = try #require(group.files.first)
            _ = try await core.removeDuplicates(scan, selected: [old.id], permanent: true)
            let remaining = try await core.listDirectory(deviceId: device.id, path: directory, sort: .init(), query: nil)
            #expect(remaining.entries.map(\.path) == [retained.path])
            _ = try await core.perform(.init(.delete, deviceID: device.id, paths: [directory]))
            print("FILEMAN_DUPLICATE_DEVICE_PASS " + device.name)
        }
        let promised = root.appending(path: "Finder " + device.name + " 2.bin")
        try await core.exportForFilePromise(deviceID: device.id, path: path, to: promised)
        #expect(try Data(contentsOf: promised) == payload)
        try Data("original".utf8).write(to: promised)
        await #expect(throws: CoreError.self) {
            try await core.exportForFilePromise(deviceID: device.id, path: path, to: promised)
        }
        #expect(try Data(contentsOf: promised) == Data("original".utf8))
        let handle = try await core.resolvePreviewFile(deviceId: device.id, path: path)
        #expect(handle.isTempCache)
        #expect(try Data(contentsOf: handle.localPath) == payload)
        await core.releasePreviewFile(handle)
        #expect(!FileManager.default.fileExists(atPath: handle.localPath.path))
        let dir = (path as NSString).deletingLastPathComponent
        let listing = try await core.listDirectory(deviceId: device.id, path: dir, sort: .init(), query: "文本")
        #expect(listing.entries.map(\.name) == [name])
        _ = try await core.perform(.init(.mkdir, deviceID: device.id, destination: dir, name: "new"))
        _ = try await core.perform(.init(.touch, deviceID: device.id, destination: dir + "/new", name: "empty"))
        _ = try await core.perform(.init(.rename, deviceID: device.id, paths: [dir + "/new/empty"], name: "other"))
        _ = try await core.perform(.init(.delete, deviceID: device.id, paths: [dir + "/new"]))
    }
    let pair = try await core.beginTool().checksums([.init(deviceID: ssh.id, path: sshFile),
                                                    .init(deviceID: android.id, path: phoneFile)])
    #expect(pair.count == 2 && pair[0] == pair[1])
    await #expect(throws: CoreError.self) {
        try await core.beginTool().checksums([.init(deviceID: dav.id, path: "/short.bin")])
    }
    let session = UUID()
    let first = try core.beginTool(session: session)
    let signals = AsyncStream<UInt64>.makeStream()
    let read = Task {
        defer { signals.continuation.finish() }
        return try await first.checksums([.init(deviceID: dav.id, path: "/slow.bin")]) { p in
            signals.continuation.yield(p.completed)
        }
    }
    for await bytes in signals.stream where bytes > 0 { break }
    let second = try core.beginTool(session: session)
    await #expect(throws: CoreError.cancelled) { try await read.value }
    #expect(try await second.checksums([localSource]) == [pair[0]])
    print("FILEMAN_REMOTE_CHECKSUM_PASS cross-device iOS-gate truncation cancel restart")
    let delivered = root.appending(path: "Folder 2")
    try await core.exportForFilePromise(deviceID: dav.id, path: "/source", to: delivered)
    #expect(try Data(contentsOf: delivered.appending(path: name)) == payload)
    await #expect(throws: CoreError.self) {
        try await core.exportForFilePromise(deviceID: dav.id, path: "/short.bin", to: download.appending(path: "truncated"))
    }
    let promise = Task {
        try await core.exportForFilePromise(deviceID: dav.id, path: "/slow.bin", to: download.appending(path: "cancelled"))
    }
    for _ in 0..<150 {
        if await core.currentTasks().contains(where: { $0.sourcePaths == ["/slow.bin"] && $0.status == .running && $0.progress.bytesTransferred > 0 }) {
            promise.cancel()
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    await #expect(throws: CoreError.cancelled) { try await promise.value }
    #expect(try FileManager.default.contentsOfDirectory(atPath: download.path) == [name])
    print("FILEMAN_REMOTE_EXPORT_PASS DAV SFTP ADB OHOS iOS folder collision truncation cancel")
    let duplicate = try await core.perform(.init(.copy, deviceID: dav.id, paths: ["/source/" + name], destination: "/source"))
    #expect(duplicate.destinations == ["/source/data ' 文本 #+% 2.txt"])
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.copy, deviceID: dav.id, targetDeviceID: "local", paths: ["/short.bin"], destination: download.path))
    }
    let davRoot = ToolFile(deviceID: dav.id, path: "/source")
    let staleScan = try await core.beginTool().duplicates(in: davRoot)
    let staleID = try #require(staleScan.groups.first?.files.first { $0.path == duplicate.destinations[0] }?.id)
    try await core.disconnect(dav.id)
    try await core.connect(dav.id)
    await #expect(throws: CoreError.self) {
        try await core.removeDuplicates(staleScan, selected: [staleID], permanent: true)
    }
    let scan = try await core.beginTool().duplicates(in: davRoot)
    #expect(scan.totalGroups == 1 && scan.redundantBytes == UInt64(payload.count))
    let selected = try #require(scan.groups.first?.files.first { $0.path == duplicate.destinations[0] }?.id)
    await #expect(throws: CoreError.self) {
        try await core.removeDuplicates(scan, selected: [selected], permanent: false)
    }
    let removed = try await core.removeDuplicates(scan, selected: [selected], permanent: true)
    #expect(removed.task.opType == .delete)
    let remaining = try await core.listDirectory(deviceId: dav.id, path: "/source", sort: .init(), query: nil)
    #expect(remaining.entries.map(\.name) == [name])
    print("FILEMAN_REMOTE_DUPLICATE_PASS WebDAV scan reconnect stale-selection delete iOS-gate")
    let transfer = Task {
        try await core.perform(.init(.copy, deviceID: dav.id, targetDeviceID: "local", paths: ["/slow.bin"], destination: download.path))
    }
    for _ in 0..<150 {
        if let running = await core.currentTasks().first(where: { $0.sourcePaths == ["/slow.bin"] && $0.status == .running && $0.progress.bytesTransferred > 0 }) {
            core.cancelTask(running.id)
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    do {
        _ = try await transfer.value
        Issue.record("Cancelled transfer succeeded")
    } catch CoreError.cancelled { }
    #expect(try FileManager.default.contentsOfDirectory(atPath: download.path) == [name])
    let corrupt = root.appending(path: "sensitive.txt")
    let before = Data("corrupt-me".utf8)
    try before.write(to: corrupt)
    do {
        _ = try await core.perform(.init(.move, targetDeviceID: dav.id, paths: [corrupt.path], destination: "/"))
        Issue.record("Corrupted move succeeded")
    } catch CoreError.io(let detail) {
        #expect(detail.contains("Move verification failed"))
    }
    #expect(try Data(contentsOf: corrupt) == before)
    let after = try await core.listDirectory(deviceId: dav.id, path: "/", sort: .init(), query: nil, showHidden: true)
    #expect(!after.entries.contains { $0.name == "sensitive.txt" || $0.name.hasPrefix(".fileman-") })

    let moved = root.appending(path: "moving")
    try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: false)
    try payload.write(to: moved.appending(path: name))
    try Data().write(to: moved.appending(path: "empty"))
    _ = try await core.perform(.init(.move, targetDeviceID: dav.id, paths: [moved.path], destination: "/"))
    #expect(!FileManager.default.fileExists(atPath: moved.path))
    #expect(try Data(contentsOf: root.appending(path: "trash/moving/" + name)) == payload)
    for (from, to, src, dst) in [(dav.id, ssh.id, "/", "/home"), (ssh.id, android.id, "/home", "/sdcard"),
                                  (android.id, harmony.id, "/sdcard", media), (harmony.id, ios.id, media, "/"),
                                  (ios.id, "local", "/", download.path)] {
        let path = (src as NSString).appendingPathComponent("moving")
        let result = try await core.perform(.init(.move, deviceID: from, targetDeviceID: to, paths: [path], destination: dst))
        #expect(result.task.progress.bytesTransferred == UInt64(payload.count))
        let items = try await core.listDirectory(deviceId: from, path: src, sort: .init(), query: nil, showHidden: true)
        #expect(!items.entries.contains { $0.name == "moving" || $0.name.hasPrefix(".fileman-") })
    }
    #expect(try Data(contentsOf: download.appending(path: "moving/" + name)) == payload)
    #expect(try Data(contentsOf: download.appending(path: "moving/empty")).isEmpty)
    var keyLogin = ssh
    let identity: String = try #require(env["FILEMAN_TEST_IDENTITY"])
    keyLogin.privateKeyPath = identity
    try await core.saveConnection(keyLogin)
    core.shutdown()
    let restored = try await core.bootstrap()
    #expect(restored.devices.filter { $0.status == .disconnected }.count == devices.count)
    for device in devices {
        try await core.connect(device.id)
        try await core.disconnect(device.id)
        await #expect(throws: CoreError.self) {
            try await core.listDirectory(deviceId: device.id, path: device.config.rootPath ?? "/", sort: .init(), query: nil)
        }
        try await core.disconnect(device.id, forget: true)
    }
    #expect(try await core.connections().isEmpty)
    print("FILEMAN_IOS_PASS discovery pair revoke read-only partial-IO cancel unplug move preview reconnect")
    print("FILEMAN_OHOS_PASS scan copy move preview export reconnect cancel")
    if devices.contains(where: { $0.type == .smb }) { print("FILEMAN_SMB_PASS login reconnect copy move preview commands") }
    print("FILEMAN_DEVICES_PASS DAV SFTP ADB reconnect cross-copy verified-move corruption preview cancel")
}

private func exerciseHarmony(core: LiveFilemanCore, root: URL, source: RemoteConnection,
                             file: String) async throws -> RemoteConnection {
    let helper = try #require(ProcessInfo.processInfo.environment["FILEMAN_TEST_HDC"])
    let fixture = URL(filePath: helper).deletingLastPathComponent()
    let fm = FileManager.default
    let server = fixture.appending(path: "adb-start")
    #expect(!fm.fileExists(atPath: server.path))
    try await core.startADB()
    #expect(fm.fileExists(atPath: server.path))
    let targets = try await core.ohosDevices()
    #expect(targets.map(\.id) == ["USB-HDC", "127.0.0.1:7100"])
    let media = "/storage/media/100/local/files"
    var phone = RemoteConnection(type: .ohos, name: "HarmonyOS", config: .init(host: "gone", rootPath: media))
    do {
        try await core.saveConnection(phone)
        Issue.record("Offline hdc target accepted")
    } catch CoreError.deviceOffline { }
    phone.config.host = "USB-HDC"
    try await core.saveConnection(phone)
    let saved = try #require(try await core.connections().first { $0.id == phone.id })
    #expect(saved.type == .ohos && saved.config.host == "USB-HDC")
    let snapshot = try #require(try await core.listDevices().first { $0.id == phone.id })
    #expect(!snapshot.capabilities.canStream)
    try await exerciseHAP(core: core, root: root, phone: phone, fixture: fixture, media: media)
    try await exerciseThumbnails(core: core, phone: phone, folder: fixture.appending(path: "ohos" + media), remote: media)
    let many = try await core.listDirectory(deviceId: phone.id, path: media + "/many", sort: .init(), query: nil)
    #expect(many.entries.count == 81)
    #expect(many.entries.contains { $0.name == "080 ' | $test ; .txt" })
    let id = phone.id
    await #expect(throws: CoreError.self) {
        try await core.listDirectory(deviceId: id, path: "/storage/media", sort: .init(), query: nil)
    }
    await #expect(throws: CoreError.self) {
        try await core.resolvePreviewFile(deviceId: id, path: media + "/short.bin")
    }
    let bad = root.appending(path: "bad-upload")
    try Data("hdc-failure".utf8).write(to: bad)
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.move, targetDeviceID: id, paths: [bad.path], destination: media))
    }
    #expect(try Data(contentsOf: bad) == Data("hdc-failure".utf8))
    let output = root.appending(path: "interrupted")
    let promise = Task {
        try await core.exportForFilePromise(deviceID: id, path: media + "/wait.bin", to: output)
    }
    let waiting = fixture.appending(path: "waiting")
    for _ in 0..<200 {
        if fm.fileExists(atPath: waiting.path) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    promise.cancel()
    await #expect(throws: CoreError.cancelled) { try await promise.value }
    let temp = try String(contentsOf: waiting, encoding: .utf8)
    #expect(!fm.fileExists(atPath: (temp as NSString).deletingLastPathComponent))
    #expect(!fm.fileExists(atPath: output.path))
    let after = try await core.listDirectory(deviceId: id, path: media, sort: .init(), query: nil, showHidden: true)
    #expect(!after.entries.contains { $0.name.hasPrefix(".fileman-") || $0.name == "bad-upload" })
    _ = try await core.perform(.init(.copy, deviceID: source.id, targetDeviceID: id, paths: [file], destination: media))
    return phone
}
