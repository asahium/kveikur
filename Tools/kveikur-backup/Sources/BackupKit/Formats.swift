import Foundation

public enum Formats {
    /// RFC 4180: fields with a comma, quote or line break are quoted, quotes doubled; CRLF line ends.
    public static func csv(_ plays: [PlayRow]) -> String {
        func field(_ s: String?) -> String {
            guard let s else { return "" }
            guard s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return s }
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var lines = ["played_at,played_at_unix,artist,title,album,duration_seconds,path"]
        for p in plays.sorted(by: { $0.at < $1.at }) {
            lines.append([
                iso.string(from: Date(timeIntervalSince1970: p.at)), String(Int64(p.at.rounded(.down))),
                field(p.artist), field(p.title), field(p.album), p.duration.map { String(format: "%.3f", $0) } ?? "", field(p.path),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    public struct ListenBrainzResult {
        public var data: Data
        public var listens: Int
        /// Plays without an artist or a title, which ListenBrainz rejects.
        public var skipped: Int
    }

    /// A JSON array of listens (`listened_at`, `track_metadata`), the shape of ListenBrainz's own export.
    /// To submit through the API, send slices of at most 1000 as `{"listen_type": "import", "payload": [...]}`.
    public static func listenBrainz(_ plays: [PlayRow]) throws -> ListenBrainzResult {
        var listens: [[String: Any]] = []
        var skipped = 0
        for p in plays.sorted(by: { $0.at < $1.at }) {
            guard let artist = p.artist?.trimmingCharacters(in: .whitespaces), !artist.isEmpty,
                  let title = p.title?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { skipped += 1; continue }
            var info: [String: Any] = ["media_player": "Kveikur", "submission_client": "kveikur-backup"]
            if let d = p.duration, d >= 1 { info["duration"] = Int(d.rounded()) }
            var meta: [String: Any] = ["artist_name": artist, "track_name": title, "additional_info": info]
            if let album = p.album?.trimmingCharacters(in: .whitespaces), !album.isEmpty { meta["release_name"] = album }
            listens.append(["listened_at": Int(p.at.rounded(.down)), "track_metadata": meta])
        }
        let data = try JSONSerialization.data(withJSONObject: listens, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return ListenBrainzResult(data: data, listens: listens.count, skipped: skipped)
    }
}
