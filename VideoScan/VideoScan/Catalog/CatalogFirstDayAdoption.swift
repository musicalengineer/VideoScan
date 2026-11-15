// CatalogFirstDayAdoption.swift
// The app's half of GH #476 ("Catalogued is the day the file first came into
// the catalog; a rescan never moves it" — Rick 2026-11-14). The commit door
// (Core, CatalogFirstDay.swift) settles the day and writes it once; each row
// result says which day the store holds when the record did not already
// carry it. This puts that day on the record — in the same main-actor turn
// as the commit, so every later snapshot (and a held payload) carries it —
// and says so in ONE line per commit, never one per record.
//
// The row result's fingerprint is already the record's fingerprint WITH the
// day (the door computed it), so the adoption does not make the record read
// as changed and nothing is sent again.
//
// Nothing else in the app assigns `VideoRecord.firstCataloguedAt` except the
// load: not a scan, not an edit, not an import — and not a rescan's carry
// (Codex #295 F1: a day a record merely carries never decides; a rescan's
// fresh instance gets the file's day from the door, which inherits it from
// the row the instance replaces — the committer sends that relation with
// every plan that carries the instance, scoped saves included, F2).
//
// (For Rick: the store hands back a server-assigned column value, like an
// auto-increment id after an INSERT; this copies it into the object.)

import Foundation
import VideoScanCore

@MainActor
enum CatalogFirstDayAdoption {

    typealias Entry = (id: UUID, day: CatalogCommit.FirstDay)

    /// Set each adopted day on its record (the last word per id wins — a
    /// commit may carry several snapshots of one record, in order). Returns
    /// the log line, nil when there was nothing to adopt. `now`: the
    /// commit's own stamp — a record whose day IS that stamp is new today.
    static func adopt(_ entries: [Entry], onto records: [VideoRecord], now: Int64) -> String? {
        guard !entries.isEmpty else { return nil }
        var final: [UUID: CatalogCommit.FirstDay] = [:]
        for entry in entries { final[entry.id] = entry.day }
        var tally = Tally()
        for record in records {
            guard let day = final[record.id] else { continue }
            record.firstCataloguedAt = day.date
            tally.count(day, now: now)
        }
        return tally.line
    }

    /// How the adopted days divide, for the one line.
    struct Tally: Equatable {
        var new = 0
        var earlier = 0
        var unknown = 0

        mutating func count(_ day: CatalogCommit.FirstDay, now: Int64) {
            switch day {
            case .day(let seconds) where seconds == now: new += 1
            case .day: earlier += 1
            case .unknown: unknown += 1
            }
        }

        var line: String? {
            var parts: [String] = []
            if new > 0 { parts.append("\(new) record(s) new to the catalog today") }
            if earlier > 0 {
                parts.append("\(earlier) record(s) keep an earlier first day (the row each replaces, or the day it was first held)")
            }
            if unknown > 0 {
                parts.append("\(unknown) record(s) carried a first day that is not a date this catalog could have recorded — "
                             + "now unknown, never invented")
            }
            return parts.isEmpty ? nil : "Catalog store: FIRST CATALOGUED — " + parts.joined(separator: "; ")
        }
    }
}
