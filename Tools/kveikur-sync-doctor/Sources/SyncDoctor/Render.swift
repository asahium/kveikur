import Foundation

extension Report {
    public func text() -> String {
        var out: [String] = []
        func section(_ title: String) { out.append(""); out.append(title) }
        func age(_ date: Date) -> String {
            let s = now.timeIntervalSince(date)
            let abs = Swift.abs(s)
            let span = abs < 90 ? "\(Int(abs)) s" : abs < 5400 ? "\(Int(abs / 60)) min" : abs < 172_800 ? String(format: "%.1f h", abs / 3600) : String(format: "%.1f days", abs / 86_400)
            return s >= 0 ? "\(span) ago" : "in \(span)"
        }
        func stamp(_ date: Date) -> String { Self.formatter.string(from: date) }

        out.append("Sync")
        out.append("  enabled:      " + (syncEnabled.map { $0 ? "yes" : "no" } ?? "unknown"))
        if let syncFolder {
            out.append("  folder:       \(syncFolder.path) (\(folderSource))")
            if !folderExists { out.append("  WARNING: the folder does not exist") }
            else if !queueExists { out.append("  note: no queue/ folder (no device has offered a queue yet)") }
        } else {
            out.append("  folder:       none (\(folderSource))")
        }
        out.append("  local state:  \(localState.path)")

        if folderExists {
            section("Devices (\(sharedDevices.count))")
            if sharedDevices.isEmpty { out.append("  none seen") }
            for d in sharedDevices {
                out.append("  \(d.offer?.name ?? "(no offer)")  [\(d.id)]")
                if let o = d.offer {
                    out.append("    last offer \(stamp(o.writtenAt)) (\(age(o.writtenAt))), generation \(o.generation), "
                        + "\(o.playing ? "playing" : "not playing"), \(o.queueLength) tracks")
                }
                if d.eventsByYear.isEmpty { out.append("    history: no files") }
                else {
                    let years = d.eventsByYear.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
                    out.append("    history events: \(years)")
                }
            }

            section("Claims (\(claims.count))")
            if claims.isEmpty { out.append("  none") }
            for c in claims {
                let status: String
                switch c.status {
                case .current: status = "claims the current offer of \(c.source)"
                case .superseded(let g): status = "claims generation \(c.generation) of \(c.source), now at \(g)"
                case .offerMissing: status = "claims \(c.source), which has no offer file"
                }
                out.append("  \(c.by) (\(c.file)): \(status), \(age(c.at))")
            }

            section("Offers")
            out.append("  stale (older than 24 h): " + (staleOffers.isEmpty ? "none" : staleOffers.joined(separator: ", ")))
            if futureOffers.isEmpty { out.append("  dated in the future:     none") }
            for id in futureOffers {
                let o = offers.first { $0.id == id }
                out.append("  dated in the future:     \(id) by \(o.map { Int($0.writtenAt.timeIntervalSince(now)) } ?? 0) s (clock skew)")
            }

            section("Shared state")
            out.append("  likes \(sharedCounts.liked) (\(sharedCounts.likeEntries) added, \(sharedCounts.unliked) removed entries), "
                + "ratings \(sharedCounts.ratings), playlists \(sharedCounts.playlists), history events \(sharedCounts.events)")
        }

        section("Local state")
        out.append("  likes \(localCounts.liked) (\(localCounts.likeEntries) added, \(localCounts.unliked) removed entries), "
            + "ratings \(localCounts.ratings), playlists \(localCounts.playlists), history events \(localCounts.events)")

        if let c = comparison {
            section("Local against shared")
            if !c.localLoaded || !c.sharedLoaded {
                out.append("  not compared (" + (!c.localLoaded ? "local state folder" : "shared state folder") + " missing)")
            } else if c.isEmpty {
                out.append("  identical")
            } else {
                for (title, map) in [("events only in the local copy", c.eventsOnlyLocal), ("events only in the shared folder", c.eventsOnlyShared)] where !map.isEmpty {
                    out.append("  \(title): \(map.values.reduce(0, +)) (" + map.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ") + ")")
                }
                if c.likesDiffer > 0 { out.append("  likes that differ: \(c.likesDiffer)") }
                if c.likeDatesDiffer > 0 { out.append("  likes with different dates only: \(c.likeDatesDiffer)") }
                if c.ratingsDiffer > 0 { out.append("  ratings that differ: \(c.ratingsDiffer)") }
                if c.playlistsDiffer > 0 { out.append("  playlists that differ: \(c.playlistsDiffer)") }
                out.append("  (a running app merges these on its next refresh)")
            }
        }

        section("Problems")
        out.append("  iCloud placeholders not downloaded: \(placeholders.count)" + list(placeholders))
        out.append("  conflict copies: \(conflicts.count)" + list(conflicts))
        out.append("  files that do not decode: \(undecodable.count)" + list(undecodable.map { "\($0.file): \($0.reason)" }))
        for note in notes { out.append("  note: \(note)") }
        out.append("")
        out.append(problemCount == 0 ? "OK: no conflicts, nothing undecodable." : "FOUND \(problemCount) problem(s).")
        return out.joined(separator: "\n")
    }

    private func list(_ items: [String]) -> String {
        items.isEmpty ? "" : "\n" + items.map { "    - \($0)" }.joined(separator: "\n")
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}
