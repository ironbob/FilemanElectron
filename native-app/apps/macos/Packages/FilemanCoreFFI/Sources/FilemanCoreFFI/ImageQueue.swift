import Foundation
@preconcurrency import FilemanRust

private final class RenderJob: FilemanRust.ImageRenderer, Sendable {
    let render: @Sendable (URL, String) throws -> Data
    init(_ render: @escaping @Sendable (URL, String) throws -> Data) { self.render = render }

    func draw(source: String, stage: String, format: String) -> String? {
        autoreleasepool {
            do {
                let bytes = try render(URL(fileURLWithPath: source), format)
                try bytes.write(to: URL(fileURLWithPath: stage), options: .withoutOverwriting)
                return nil
            } catch { return error.localizedDescription }
        }
    }
}

extension LiveFilemanCore {
    public static func webP(_ pixels: Data, width: Int, height: Int, quality: UInt8) -> Data? {
        guard let w = UInt32(exactly: width), let h = UInt32(exactly: height) else { return nil }
        return FilemanRust.encodeWebp(pixels: pixels, width: w, height: h, quality: quality)
    }

    public func convertImages(paths: [String], directory: String, format: String, suffix: String, name: String?,
                              replace: Bool, render: @escaping @Sendable (URL, String) throws -> Data) async throws -> FileResult {
        let output = FilemanRust.ImageOutput(extension: format, suffix: suffix, name: name,
                                             directory: directory, replace: replace)
        do {
            let id = try await FilemanRust.enqueueImages(paths: paths, output: output, renderer: RenderJob(render))
            return try await completedTask(id)
        } catch { throw translated(error) }
    }
}
