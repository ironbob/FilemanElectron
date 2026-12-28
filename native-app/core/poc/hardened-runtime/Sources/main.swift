import Foundation

@_silgen_name("smb2_init_context")
func smb2_init_context() -> OpaquePointer?

@_silgen_name("smb2_destroy_context")
func smb2_destroy_context(_ ctx: OpaquePointer?)

@_silgen_name("idevice_get_device_list")
func idevice_get_device_list(
    _ devices: UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>?,
    _ count: UnsafeMutablePointer<Int32>?
) -> Int32

@_silgen_name("idevice_device_list_free")
func idevice_device_list_free(_ devices: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

func fail(_ message: String) {
    print("POC4_APP CHECK_FAILED \(message)")
    fflush(stdout)
}

let executablePath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let contentsDir = executablePath.deletingLastPathComponent().deletingLastPathComponent()
let appDir = contentsDir.deletingLastPathComponent()
let helpersDir = contentsDir.appendingPathComponent("Helpers")

print("POC4_APP bundle=\(appDir.path) path=\(ProcessInfo.processInfo.environment["PATH"] ?? "<unset>")")
fflush(stdout)

var failures = 0

if let ctx = smb2_init_context() {
    smb2_destroy_context(ctx)
    print("POC4_APP libsmb2=loaded context=ok")
} else {
    failures += 1
    fail("libsmb2 context init")
}

var deviceList: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
var deviceCount: Int32 = 0
let ideviceRC = idevice_get_device_list(&deviceList, &deviceCount)
if ideviceRC == 0 {
    if let deviceList {
        _ = idevice_device_list_free(deviceList)
    }
    print("POC4_APP libimobiledevice=loaded rc=\(ideviceRC) devices=\(deviceCount)")
} else {
    failures += 1
    fail("idevice_get_device_list rc=\(ideviceRC)")
}

func runHelper(_ name: String, args: [String], expect: String?) -> Bool {
    let tool = helpersDir.appendingPathComponent(name)
    let process = Process()
    process.executableURL = tool
    process.arguments = args
    process.environment = [
        "PATH": "/usr/bin:/bin",
        "HOME": "/tmp",
        "TMPDIR": NSTemporaryDirectory(),
        "LANG": "en_US.UTF-8",
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        print("POC4_HELPER tool=\(name) exit=-1 ok=false error=\(error.localizedDescription)")
        return false
    }
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8) ?? ""
    let firstLine = text.split(separator: "\n").first.map(String.init) ?? ""
    let outputOK = expect.map { text.contains($0) } ?? true
    let ok = process.terminationStatus == 0 && outputOK
    print("POC4_HELPER tool=\(name) exit=\(process.terminationStatus) ok=\(ok) first_line=\(firstLine)")
    fflush(stdout)
    return ok
}

let helperChecks: [(String, [String], String?)] = [
    ("adb", ["version"], "Android Debug Bridge"),
    ("hdc", ["version"], "Ver:"),
    ("7zz", ["i"], "7-Zip"),
    ("ffmpeg", ["-version"], "ffmpeg version"),
    ("idevice_id", ["-l"], nil),
]
for (name, args, expect) in helperChecks {
    if !runHelper(name, args: args, expect: expect) {
        failures += 1
    }
}

print("POC4_APP RESULT=\(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
