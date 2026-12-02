import Darwin
import Foundation

public struct ControlRequest: Codable, Equatable, Sendable {
    public var id: String
    public var command: String
    public var argument: String?

    public init(id: String = UUID().uuidString, command: String, argument: String? = nil) {
        self.id = id
        self.command = command
        self.argument = argument
    }
}

public struct ControlTrack: Codable, Equatable, Sendable {
    public var path: String
    public var title: String?
    public var artist: String?
    public var album: String?

    public init(path: String, title: String? = nil, artist: String? = nil, album: String? = nil) {
        self.path = path
        self.title = title
        self.artist = artist
        self.album = album
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public var id: String
    public var ok: Bool
    public var error: String?
    public var text: String?
    public var playing: Bool?
    public var position: TimeInterval?
    public var duration: TimeInterval?
    public var track: ControlTrack?
    public var tracks: [ControlTrack]?

    public init(id: String, ok: Bool, error: String? = nil, text: String? = nil, playing: Bool? = nil,
                position: TimeInterval? = nil, duration: TimeInterval? = nil, track: ControlTrack? = nil,
                tracks: [ControlTrack]? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
        self.text = text
        self.playing = playing
        self.position = position
        self.duration = duration
        self.track = track
        self.tracks = tracks
    }

    public static func failure(_ id: String, _ error: String) -> ControlResponse {
        ControlResponse(id: id, ok: false, error: error, text: error)
    }
}

public enum ControlCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func request(from line: Data) throws -> ControlRequest {
        try decoder.decode(ControlRequest.self, from: line)
    }

    public static func response(from line: Data) throws -> ControlResponse {
        try decoder.decode(ControlResponse.self, from: line)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

/// Same file the shared-library branch reads: `state/likes.json` with `added` and `removed` timestamps.
public enum ControlLikes {
    public static func trackID(artist: String, album: String?, title: String) -> String {
        [artist, album ?? "", title].map(normalize).joined(separator: "|")
    }

    public static func like(trackID: String, folder: URL, at: Date = Date()) throws {
        let file = folder.appendingPathComponent("likes.json")
        var state = (try? Data(contentsOf: file)).flatMap { try? decoder.decode(LikesFile.self, from: $0) } ?? LikesFile()
        state.added[trackID] = max(state.added[trackID] ?? .distantPast, at)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(state).write(to: file, options: .atomic)
    }

    public static func stateFolder() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/state", isDirectory: true)
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
    }

    private struct LikesFile: Codable {
        var added: [String: Date] = [:]
        var removed: [String: Date] = [:]
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

public enum ControlError: Error, Equatable {
    case unavailable
    case notRunning
    case timedOut
    case invalid
}

public final class ControlServer: @unchecked Sendable {
    public let socketURL: URL
    private let handler: @Sendable (ControlRequest) -> ControlResponse
    private let lock = NSLock()
    private var fd: Int32 = -1

    public static func defaultSocketURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/control.sock")
    }

    public init(socket: URL = ControlServer.defaultSocketURL(), handler: @escaping @Sendable (ControlRequest) -> ControlResponse) {
        socketURL = socket
        self.handler = handler
    }

    public func start() throws {
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(socketURL.path)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw ControlError.unavailable }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard Self.copy(socketURL.path, into: &addr) else { close(server); throw ControlError.unavailable }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(server, 8) == 0 else { close(server); throw ControlError.unavailable }
        chmod(socketURL.path, 0o600)
        lock.lock()
        fd = server
        lock.unlock()
        Thread.detachNewThread { [weak self] in self?.loop() }
    }

    public func stop() {
        lock.lock()
        let server = fd
        fd = -1
        lock.unlock()
        if server >= 0 { close(server) }
        unlink(socketURL.path)
    }

    private func loop() {
        while true {
            lock.lock()
            let server = fd
            lock.unlock()
            guard server >= 0 else { return }
            let client = accept(server, nil, nil)
            if client < 0 { if errno == EBADF || errno == EINVAL { return }; continue }
            reply(client)
            close(client)
        }
    }

    private func reply(_ client: Int32) {
        guard let line = Self.readLine(client), let request = try? ControlCodec.request(from: line) else {
            let data = (try? ControlCodec.encode(ControlResponse.failure("", "invalid request"))) ?? Data()
            Self.writeAll(client, data)
            return
        }
        let response = handler(request)
        Self.writeAll(client, (try? ControlCodec.encode(response)) ?? Data())
    }

    static func copy(_ path: String, into addr: inout sockaddr_un) -> Bool {
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dest in
                for (i, byte) in bytes.enumerated() { dest[i] = byte }
            }
        }
        return true
    }

    static func readLine(_ fd: Int32, limit: Int = 1_000_000) -> Data? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < limit {
            let n = read(fd, &byte, 1)
            if n == 0 { return data.isEmpty ? nil : data }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if byte == 0x0A { return data }
            data.append(byte)
        }
        return nil
    }

    static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = write(fd, base + sent, raw.count - sent)
                if n < 0 { if errno == EINTR { continue }; return }
                sent += n
            }
        }
    }
}

public enum ControlClient {
    public static func send(_ request: ControlRequest, socket url: URL = ControlServer.defaultSocketURL(), timeout: TimeInterval = 2) throws -> ControlResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlError.unavailable }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard ControlServer.copy(url.path, into: &addr) else { throw ControlError.unavailable }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected != 0 { throw errno == ENOENT || errno == ECONNREFUSED ? ControlError.notRunning : ControlError.unavailable }
        ControlServer.writeAll(fd, try ControlCodec.encode(request))
        guard let line = ControlServer.readLine(fd) else { throw ControlError.timedOut }
        return try ControlCodec.response(from: line)
    }
}
