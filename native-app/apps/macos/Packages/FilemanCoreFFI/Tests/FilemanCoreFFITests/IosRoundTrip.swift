@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseIOS(core: LiveFilemanCore, root: URL, adb: UInt16, ssh: RemoteConnection,
                 payload: Data, name: String) async throws -> RemoteConnection {
    let base = URL(filePath: try #require(ProcessInfo.processInfo.environment["FILEMAN_TEST_AFC"]))
    let fm = FileManager.default
    func mark(_ name: String) throws { try Data().write(to: base.appending(path: name)) }
    func clear(_ name: String) throws { try fm.removeItem(at: base.appending(path: name)) }
    func clean() throws -> Bool {
        let paths = try fm.contentsOfDirectory(atPath: base.appending(path: "media").path)
        return !paths.contains { $0.hasPrefix(".fileman-") || $0 == "interrupted" }
    }
    let before = try await core.connections().count
    #expect(try await core.refreshUSB(adbPort: adb))
    #expect(try await !core.refreshUSB(adbPort: adb))
    #expect(try await core.connections().count == before)
    let found = try await core.workspace()
    let detected = try #require(found.devices.first { $0.deviceType == .ios })
    let udid = try #require(detected.config?.host)
    #expect(detected.pairingStatus == .unpaired && detected.status == .disconnected)
    #expect(found.sections.flatMap(\.entries).contains { $0.deviceId == detected.id && $0.subtitleKey == "native.devices.unpaired" })
    let android = try #require(found.devices.first { $0.config?.host == "locked" })
    #expect(android.pairingStatus == .unpaired)
    let auth = base.deletingLastPathComponent().appending(path: "android/allowed")
    try Data().write(to: auth)
    #expect(try await core.refreshUSB(adbPort: adb))
    let next = try await core.listDevices()
    #expect(next.contains { $0.id == android.id && $0.pairingStatus == .paired })
    try fm.removeItem(at: auth)
    await #expect(throws: CoreError.self) { try await core.connect(detected.id) }
    #expect(!fm.fileExists(atPath: base.appending(path: "prompt").path))
    try mark("denied")
    await #expect(throws: CoreError.self) { try await core.pairIOS(udid) }
    try clear("denied")
    try await core.pairIOS(udid)
    #expect(try await core.iosDevices().first?.authorized == true)
    try await core.connect(detected.id)
    try await core.disconnect(detected.id)
    let phone = RemoteConnection(type: .ios, name: "iPhone", config: .init(host: udid, rootPath: "/"))
    try await core.saveConnection(phone)
    let id = phone.id
    let devices = try await core.listDevices().filter { $0.deviceType == .ios }
    #expect(devices.count == 1 && devices.first?.capabilities.canStream == true)
    try await exerciseThumbnails(core: core, phone: phone, folder: base.appending(path: "media/DCIM"), remote: "/DCIM")
    let camera = try await core.listDirectory(deviceId: id, path: "/DCIM", sort: .init(), query: nil)
    #expect(camera.entries.first?.size == 6 && camera.entries.first?.modifiedTime != nil)
    await #expect(throws: CoreError.self) { try await core.perform(.init(.mkdir, deviceID: id, destination: "/DCIM", name: "blocked")) }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.mkdir, deviceID: id, destination: "/", name: "denied")) }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.delete, deviceID: id, paths: ["/DCIM/photo.heic"])) }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.touch, deviceID: id, destination: "/alias", name: "blocked")) }
    #expect(try fm.contentsOfDirectory(atPath: base.appending(path: "media/DCIM").path) == ["photo.heic"])
    try mark("revoked")
    do {
        _ = try await core.listDirectory(deviceId: id, path: "/", sort: .init(), query: nil)
        Issue.record("A stale pair record authorized AFC")
    } catch CoreError.pairingRequired { }
    let stale = try #require(try await core.listDevices().first { $0.id == id })
    #expect(stale.status == .disconnected && stale.pairingStatus == .unpaired)
    try await core.pairIOS(udid)
    try await core.connect(id)
    let local = root.appending(path: "interrupted")
    try payload.write(to: local)
    try mark("full")
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.move, targetDeviceID: id, paths: [local.path], destination: "/"))
    }
    try clear("full")
    #expect(try clean())
    try mark("slow")
    let task = Task { try await core.perform(.init(.move, targetDeviceID: id, paths: [local.path], destination: "/")) }
    for _ in 0..<200 {
        if fm.fileExists(atPath: base.appending(path: "writing").path) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(fm.fileExists(atPath: base.appending(path: "writing").path))
    task.cancel()
    await #expect(throws: CoreError.cancelled) { try await task.value }
    try clear("slow")
    #expect(try clean())
    #expect(try Data(contentsOf: local) == payload)
    _ = try await core.perform(.init(.copy, deviceID: ssh.id, targetDeviceID: id, paths: ["/home/source"], destination: "/"))
    #expect(try Data(contentsOf: base.appending(path: "media/source/" + name)) == payload)
    try mark("unplug-on-read")
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.move, deviceID: id, targetDeviceID: "local", paths: ["/source/" + name], destination: root.path))
    }
    #expect(try await core.refreshUSB(adbPort: adb))
    #expect(try await core.listDevices().contains { $0.id == id && $0.status == .disconnected })
    #expect(try Data(contentsOf: base.appending(path: "media/source/" + name)) == payload)
    #expect(!fm.fileExists(atPath: root.appending(path: name).path))
    try clear("unplug-on-read")
    try clear("unplugged")
    _ = try await core.refreshUSB(adbPort: adb)
    try await core.connect(id)
    return phone
}
