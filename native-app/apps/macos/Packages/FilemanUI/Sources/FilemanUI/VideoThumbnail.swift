import CoreGraphics
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswscale

/// Decode one frame from a local container with the player's bundled libraries.
/// Do not follow playlists, network URLs, or sidecar media during directory browsing.
enum VideoThumbnail {
    @concurrent
    static func firstFrame(_ data: Data) async -> CGImage? {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            try data.write(to: url, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: url) }
            return await frame(url)
        } catch { return nil }
    }

    @concurrent
    static func frame(_ url: URL) async -> CGImage? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        av_dict_set(&options, "protocol_whitelist", "file", 0)
        av_dict_set(&options, "format_whitelist",
                    "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,asf,flv,mpeg,mpegts,ogg,rm,mxf,dv,roq,h264,hevc", 0)
        av_dict_set(&options, "probesize", "2097152", 0)
        av_dict_set(&options, "analyzeduration", "1500000", 0)
        var input: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&input, url.path, nil, &options) == 0, let container = input else { return nil }
        defer { avformat_close_input(&input) }
        guard avformat_find_stream_info(container, nil) >= 0, !Task.isCancelled else { return nil }
        var codec: UnsafePointer<AVCodec>?
        let index = av_find_best_stream(container, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0)
        guard index >= 0, let codec, let stream = container.pointee.streams[Int(index)],
              let parameters = stream.pointee.codecpar else { return nil }
        var decoder = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&decoder) }
        guard let context = decoder, avcodec_parameters_to_context(context, parameters) >= 0 else { return nil }
        context.pointee.thread_count = 1
        context.pointee.max_pixels = 8192 * 4320
        guard avcodec_open2(context, codec, nil) >= 0 else { return nil }

        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
        }
        guard let packet, let frame else { return nil }
        for _ in 0..<256 {
            guard !Task.isCancelled else { return nil }
            let eof = av_read_frame(container, packet) < 0
            defer { av_packet_unref(packet) }
            if !eof && packet.pointee.stream_index != index { continue }
            guard avcodec_send_packet(context, eof ? nil : packet) >= 0 else { return nil }
            if avcodec_receive_frame(context, frame) == 0 { return scaled(frame) }
            if eof { break }
        }
        return nil
    }

    private static func scaled(_ frame: UnsafeMutablePointer<AVFrame>) -> CGImage? {
        let width = frame.pointee.width, height = frame.pointee.height
        guard width > 0, height > 0 else { return nil }
        let factor = min(1, 208 / Double(max(width, height)))
        let w = max(1, Int32(Double(width) * factor)), h = max(1, Int32(Double(height) * factor))
        var output = av_frame_alloc()
        let scaler = sws_alloc_context()
        defer {
            av_frame_free(&output)
            sws_freeContext(scaler)
        }
        guard let output, let scaler else { return nil }
        output.pointee.format = AV_PIX_FMT_RGBA.rawValue
        output.pointee.width = w
        output.pointee.height = h
        guard sws_scale_frame(scaler, output, frame) >= 0, let rgba = output.pointee.data.0 else { return nil }
        let stride = Int(output.pointee.linesize.0)
        guard stride >= Int(w) * 4,
              let provider = CGDataProvider(data: Data(bytes: rgba, count: stride * Int(h)) as CFData) else { return nil }
        return CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
