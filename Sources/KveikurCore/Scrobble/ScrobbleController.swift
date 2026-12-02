import Combine
import Foundation

/// Watches playback once a second, counts real listening time and submits plays to Last.fm / ListenBrainz.
@MainActor
public final class ScrobbleController: ObservableObject {
    /// Opens the Last.fm approval page; set by the app (NSWorkspace / UIApplication).
    public var openURL: (URL) -> Void = { _ in }
    /// A play crossed the scrobble threshold; fired even with no service connected (local history).
    public var onListen: ((TrackMetadata, Date, TimeInterval) -> Void)?
    /// Stores plays pulled from Last.fm (scrobbles from other devices and the past); returns how many were new.
    public var onImport: (([ImportedPlay]) async -> Int)?
    @Published public private(set) var importing = false
    private var importTimer: Timer?

    @Published public var lastfmEnabled: Bool { didSet { defaults.set(lastfmEnabled, forKey: "lastfmEnabled") } }
    @Published public var lastfmKey: String { didSet { defaults.set(lastfmKey, forKey: "lastfmKey") } }
    @Published public var lastfmSecret: String { didSet { defaults.set(lastfmSecret, forKey: "lastfmSecret") } }
    @Published public private(set) var lastfmUser: String { didSet { defaults.set(lastfmUser, forKey: "lastfmUser") } }
    @Published public private(set) var lastfmConnecting = false
    @Published public var listenbrainzEnabled: Bool { didSet { defaults.set(listenbrainzEnabled, forKey: "listenbrainzEnabled") } }
    @Published public var listenbrainzToken: String { didSet { defaults.set(listenbrainzToken, forKey: "listenbrainzToken") } }
    @Published public private(set) var listenbrainzUser: String { didSet { defaults.set(listenbrainzUser, forKey: "listenbrainzUser") } }
    @Published public private(set) var status = ""
    @Published public private(set) var pending = 0

    private var lastfmSession: String { didSet { defaults.set(lastfmSession, forKey: "lastfmSession") } }
    private let player: PlayerController
    private let metadata: MetadataStore
    private let queue = ScrobbleQueue()
    private let defaults = UserDefaults.standard
    private var timer: Timer?

    private var trackURL: URL?
    private var trackMeta: TrackMetadata?
    private var track: ScrobbleTrack?
    private var counter = ListenCounter(duration: 0)
    private var listenedBeforeMeta: TimeInterval = 0
    private var startedAt: Date?
    private var sentNowPlaying = false
    private var lastTick = Date()
    private var lastPosition: TimeInterval = 0

    public init(player: PlayerController, metadata: MetadataStore) {
        self.player = player
        self.metadata = metadata
        lastfmEnabled = defaults.bool(forKey: "lastfmEnabled")
        lastfmKey = defaults.string(forKey: "lastfmKey") ?? ""
        lastfmSecret = defaults.string(forKey: "lastfmSecret") ?? ""
        lastfmSession = defaults.string(forKey: "lastfmSession") ?? ""
        lastfmUser = defaults.string(forKey: "lastfmUser") ?? ""
        listenbrainzEnabled = defaults.bool(forKey: "listenbrainzEnabled")
        listenbrainzToken = defaults.string(forKey: "listenbrainzToken") ?? ""
        listenbrainzUser = defaults.string(forKey: "listenbrainzUser") ?? ""
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = 0.3
        flush()
        importTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.importHistory() }
        }
        importTimer?.tolerance = 120
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.importHistory() }
    }

    public var lastfmConnected: Bool { !lastfmSession.isEmpty }

    /// Fills local history with scrobbles made elsewhere (phone, other players) since the last import.
    /// The first run pulls the whole Last.fm history, 200 plays per request.
    public func importHistory() {
        guard lastfmEnabled, lastfmConnected, !lastfmUser.isEmpty, let store = onImport, !importing else { return }
        importing = true
        let user = lastfmUser, key = lastfmKey, secret = lastfmSecret
        let since = defaults.integer(forKey: "lastfmImportedUntil")
        Task {
            defer { importing = false }
            var newest = since
            var added = 0
            var page = 1
            do {
                while true {
                    let r = try await LastFMService.recentTracks(user: user, apiKey: key, secret: secret, from: since + 1, page: page)
                    newest = max(newest, r.plays.map { Int($0.at.timeIntervalSince1970) }.max() ?? 0)
                    added += await store(r.plays)
                    if since == 0, r.pages > 1 { status = "Importing Last.fm history… \(page)/\(r.pages)" }
                    guard page < r.pages else { break }
                    page += 1
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                defaults.set(newest, forKey: "lastfmImportedUntil")
                if added > 0 || since == 0 { status = "Imported \(added) plays from Last.fm" }
            } catch {
                status = "Last.fm history: \(error.localizedDescription)"
            }
        }
    }

    /// Takes over a session created on another device (the Mac build passes its own when installing the iPhone app).
    public func adoptLastFM(key: String, secret: String, session: String, user: String) {
        guard !lastfmConnected, !key.isEmpty, !secret.isEmpty, !session.isEmpty, !user.isEmpty else { return }
        lastfmKey = key
        lastfmSecret = secret
        lastfmSession = session
        lastfmUser = user
        lastfmEnabled = true
        status = "Connected to Last.fm as \(user)"
        flush()
    }

    private var services: [any ScrobbleService] {
        var s: [any ScrobbleService] = []
        if lastfmEnabled, lastfmConnected { s.append(LastFMService(apiKey: lastfmKey, secret: lastfmSecret, sessionKey: lastfmSession)) }
        if listenbrainzEnabled, !listenbrainzUser.isEmpty { s.append(ListenBrainzService(token: listenbrainzToken)) }
        return s
    }

    // MARK: Playback tracking

    private func tick() {
        let now = Date()
        let delta = min(now.timeIntervalSince(lastTick), 2)
        lastTick = now
        let url = player.currentURL
        let pos = player.position
        let restarted = url == trackURL && counter.reported && lastPosition > 10 && pos < 3
        if url != trackURL || restarted { begin(url) }
        lastPosition = pos
        guard url != nil, player.isPlaying else { return }
        if startedAt == nil { startedAt = now.addingTimeInterval(-pos) }
        if !sentNowPlaying, let t = track { sendNowPlaying(t) }
        if track == nil {
            listenedBeforeMeta += delta
        } else if counter.add(delta), var t = track {
            t.timestamp = Int((startedAt ?? now).timeIntervalSince1970)
            submit(t)
        }
    }

    private func begin(_ url: URL?) {
        trackURL = url
        trackMeta = nil
        track = nil
        counter = ListenCounter(duration: 0)
        listenedBeforeMeta = 0
        startedAt = nil
        sentNowPlaying = false
        guard let url else { return }
        Task {
            guard let m = await metadata.metadata(for: url), url == trackURL else { return }
            trackMeta = m
            track = ScrobbleTrack(m, startedAt: Date())
            counter = ListenCounter(duration: m.duration)
            if listenedBeforeMeta > 0, counter.add(listenedBeforeMeta), var t = track {
                t.timestamp = Int((startedAt ?? Date()).timeIntervalSince1970)
                submit(t)
            }
        }
    }

    private func sendNowPlaying(_ t: ScrobbleTrack) {
        sentNowPlaying = true
        let s = services
        guard !s.isEmpty else { return }
        Task.detached {
            for svc in s { try? await svc.nowPlaying(t) }
        }
    }

    private func submit(_ t: ScrobbleTrack) {
        if let m = trackMeta { onListen?(m, Date(timeIntervalSince1970: TimeInterval(t.timestamp)), counter.listened) }
        let ids = services.map(\.id)
        guard !ids.isEmpty else { return }
        Task {
            await queue.add(t, for: ids)
            flush()
        }
    }

    public func flush() {
        let s = services
        Task {
            await queue.flush(s)
            let ids = s.map(\.id)
            var n = 0
            for id in ids { n += await queue.count(for: id) }
            pending = n
            if let e = await queue.lastError { status = e } else if !ids.isEmpty { status = "Up to date" }
        }
    }

    // MARK: Accounts

    /// Opens the Last.fm approval page, then polls for the session for up to two minutes.
    public func connectLastFM() {
        let key = lastfmKey.trimmingCharacters(in: .whitespaces)
        let secret = lastfmSecret.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !secret.isEmpty else { status = "Enter the API key and shared secret first"; return }
        lastfmConnecting = true
        status = "Approve Kveikur in the browser…"
        Task {
            defer { lastfmConnecting = false }
            do {
                let token = try await LastFMService.requestToken(apiKey: key, secret: secret)
                openURL(LastFMService.authURL(apiKey: key, token: token))
                for _ in 0..<60 {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    if let (name, sk) = try? await LastFMService.session(apiKey: key, secret: secret, token: token) {
                        lastfmSession = sk
                        lastfmUser = name
                        lastfmEnabled = true
                        status = "Connected to Last.fm as \(name)"
                        flush()
                        importHistory()
                        return
                    }
                }
                status = "Last.fm approval timed out"
            } catch {
                status = "Last.fm: \(error.localizedDescription)"
            }
        }
    }

    public func disconnectLastFM() {
        defaults.removeObject(forKey: "lastfmImportedUntil")
        lastfmSession = ""
        lastfmUser = ""
        lastfmEnabled = false
        Task { await queue.discard("lastfm") }
    }

    public func connectListenBrainz() {
        let token = listenbrainzToken.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { return }
        status = "Checking ListenBrainz token…"
        Task {
            do {
                listenbrainzUser = try await ListenBrainzService.validate(token: token)
                listenbrainzEnabled = true
                status = "Connected to ListenBrainz as \(listenbrainzUser)"
                flush()
            } catch {
                listenbrainzUser = ""
                status = "ListenBrainz: \(error.localizedDescription)"
            }
        }
    }

    public func disconnectListenBrainz() {
        listenbrainzUser = ""
        listenbrainzEnabled = false
        Task { await queue.discard("listenbrainz") }
    }
}
