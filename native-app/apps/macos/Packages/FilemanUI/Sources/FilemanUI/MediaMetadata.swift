import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import Libavcodec
import Libavformat
import Libavutil

enum MediaMetadata {
    typealias Fields = [(String, String)]

    static func supports(_ name: String) -> Bool {
        if let kind = FileKindRegistry.resolve(name)?.kind, ["audio", "video", "image"].contains(kind) { return true }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio)
    }

    @concurrent static func read(_ url: URL, name: String) async -> Fields {
        guard url.isFileURL, !Task.isCancelled else { return [] }
        let ext = (name as NSString).pathExtension
        if FileKindRegistry.resolve(name)?.kind == "image" || UTType(filenameExtension: ext)?.conforms(to: .image) == true {
            return imageFields(url)
        }
        return streamFields(url)
    }

    private static func imageFields(_ url: URL) -> Fields {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [] }
        var rows = Fields()
        if let w = meta[kCGImagePropertyPixelWidth], let h = meta[kCGImagePropertyPixelHeight] {
            rows.append(("dimensions", "\(w) × \(h)"))
        }
        if let profile = meta[kCGImagePropertyProfileName] ?? meta[kCGImagePropertyColorModel] {
            rows.append(("profile", "\(profile)"))
        }
        if let depth = meta[kCGImagePropertyDepth] { rows.append(("depth", "\(depth) bit")) }
        if let tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any], let model = tiff[kCGImagePropertyTIFFModel] {
            rows.append(("camera", "\(model)"))
        }
        if let exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            if let date = exif[kCGImagePropertyExifDateTimeOriginal] { rows.append(("shot", "\(date)")) }
            if let lens = exif[kCGImagePropertyExifLensModel] { rows.append(("lens", "\(lens)")) }
            if let f = exif[kCGImagePropertyExifFNumber] { rows.append(("aperture", "ƒ/\(f)")) }
            if let iso = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let value = iso.first {
                rows.append(("iso", value.stringValue))
            }
        }
        return rows
    }

    private static func streamFields(_ url: URL) -> Fields {
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        av_dict_set(&options, "protocol_whitelist", "file", 0)
        av_dict_set(&options, "format_whitelist",
                    "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,asf,flv,mpeg,mpegts,ogg,rm,mxf,dv,roq,h264,hevc,mp3,flac,aac,wav,ape,aiff,amr,ac3,eac3,caf", 0)
        av_dict_set(&options, "probesize", "2097152", 0)
        av_dict_set(&options, "analyzeduration", "1500000", 0)
        var input: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&input, url.path, nil, &options) == 0, let container = input else { return [] }
        defer { avformat_close_input(&input) }
        guard avformat_find_stream_info(container, nil) >= 0, !Task.isCancelled else { return [] }
        let source = container.pointee
        var rows = Fields()
        if source.duration > 0 {
            rows.append(("duration", String(format: "%.2f s", Double(source.duration) / Double(AV_TIME_BASE))))
        }
        if source.bit_rate > 0 { rows.append(("bitrate", "\(source.bit_rate / 1000) kb/s")) }
        var subtitles = [String]()
        for index in 0..<Int(source.nb_streams) {
            guard let stream = source.streams[index], let params = stream.pointee.codecpar?.pointee,
                  let codecName = avcodec_get_name(params.codec_id) else { continue }
            let codec = String(cString: codecName).uppercased()
            let rate = params.bit_rate > 0 ? " · \(params.bit_rate / 1000) kb/s" : ""
            switch params.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                guard stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { continue }
                rows.append(("videoCodec", codec + rate))
                if params.width > 0 && params.height > 0 {
                    rows.append(("dimensions", "\(params.width) × \(params.height)"))
                }
                let fps = av_guess_frame_rate(container, stream, nil)
                if fps.num > 0 && fps.den > 0 {
                    rows.append(("frameRate", String(format: "%.2f fps", Double(fps.num) / Double(fps.den))))
                }
            case AVMEDIA_TYPE_AUDIO:
                rows.append(("audioCodec", codec + rate))
                if params.sample_rate > 0 { rows.append(("sampleRate", "\(params.sample_rate) Hz")) }
                if params.ch_layout.nb_channels > 0 { rows.append(("channels", "\(params.ch_layout.nb_channels)")) }
            case AVMEDIA_TYPE_SUBTITLE:
                subtitles.append(codec)
            default: break
            }
        }
        if !subtitles.isEmpty { rows.append(("subtitles", subtitles.joined(separator: ", "))) }
        for key in ["title", "artist", "album", "date"] {
            if let value = av_dict_get(source.metadata, key, nil, 0)?.pointee.value {
                rows.append((key, String(String(cString: value).prefix(512))))
            }
        }
        return rows
    }
}

struct MediaDetails: View {
    let title: String
    let fields: MediaMetadata.Fields?
    @ObservedObject private var appearance = AppearanceManager.shared

    var body: some View {
        let theme = appearance.theme
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "info.circle").font(.headline).lineLimit(1).truncationMode(.middle)
            Divider()
            ScrollView {
                if let fields {
                    if fields.isEmpty { Text(L10n.t("native.info.noMedia")).foregroundStyle(.secondary) }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        ForEach(fields.indices, id: \.self) { index in
                            GridRow {
                                Text(L10n.t("native.info." + fields[index].0))
                                    .foregroundStyle(Color(nsColor: theme.secondary)).gridColumnAlignment(.trailing)
                                Text(fields[index].1).monospacedDigit().textSelection(.enabled)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }.foregroundStyle(Color(nsColor: theme.ink)).padding(12).themePanel()
    }
}

struct PlayerInfo: View {
    let url: URL
    let title: String
    @State private var fields: MediaMetadata.Fields?
    var body: some View {
        MediaDetails(title: title, fields: fields)
            .frame(width: 336, height: 280)
            .task { fields = await MediaMetadata.read(url, name: title) }
    }
}
