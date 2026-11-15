// CatalogFirstDay.swift
// The day a record FIRST came into the catalog (GH #476; Rick 2026-11-14:
// "Catalogued is the day the file first came into the catalog; a rescan
// never moves it"). One sentence: the commit door writes
// `files.catalogued_at` once, at the insert, and nothing ever changes it.
//
// Why the door decides. Only the door knows whether an id is new to the
// store; a scan re-stamps `scannedAt` every time, and `pending_rows
// .queued_at` moves with every re-put of a held payload. For a record the
// store has NO `files` row for, DURABLE evidence decides, in this order
// (`evidence`) — and the snapshot's own `firstCataloguedAt` never does
// (Codex #295 F1: nothing proves where a carried value came from; it could
// fill a legacy payload's unknown, or replace a held day with an invented
// one). The record's field is only the door's answer, mirrored for display:
//
//   a held payload exists        the payload's day; a payload with none
//                                (held before this change) is UNKNOWN —
//                                never `queued_at`, never "now", never the
//                                snapshot's;
//   else it replaces stored rows the EARLIEST day of the rows it replaces
//                                (a rescan re-minted the id — P0
//                                2026-10-22); any one of them unknown →
//                                unknown. The relation is evidence on its
//                                own: it counts on the record's FIRST save
//                                even when the purge is not in that plan (a
//                                scoped save — Codex #295 F2);
//   else                         this commit's `now`: the true first day.
//
// A record that HAS a `files` row is never settled again: the column is what
// it is (no UPDATE names it — CatalogFirstDaySensorTests), and a NULL stays
// NULL (DECISIONS 2026-10-23: never back-filled).
//
// What counts as a day. Evidence is a date this catalog could have recorded:
// 2020-01-01 … the commit's `now`. Anything else — text that is not a date,
// a number, 0, a negative — is UNKNOWN, never clamped to now: an invented
// day shown as a fact is worse than none. The UPPER bound is judged once,
// at the insert, where the column is written for good: while a record is
// only held its payload's day is KEPT as it is (`plausible`), so a clock
// that steps back between hold and hash does not erase it (F1). A row
// inserted while the clock is still behind its held day gets NULL: it
// cannot claim a day after its own commit.
//
// Cost: one indexed read for a record that is new or held (its payload);
// at most two more per replaced id, only when it has no payload. A record
// with a `files` row costs nothing extra. Measured in
// CatalogFirstDayScaleTests.
//
// (For Rick: a write-once column. The rule is a pure function over what the
// parking lot says and what the replaced rows say; `Int64??` below is a
// three-state value — no payload / payload with no day / payload with a
// day — like `std::optional<std::optional<int64_t>>`.)

import Foundation

extension CatalogCommit {

    /// The first-catalogued day the store ends up holding for a record.
    public enum FirstDay: Sendable, Equatable {
        /// Unix seconds.
        case day(Int64)
        /// Not on record, and never invented.
        case unknown

        public var seconds: Int64? {
            if case .day(let seconds) = self { return seconds }
            return nil
        }

        public var date: Date? {
            seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }

        init(_ seconds: Int64?) {
            self = seconds.map(FirstDay.day) ?? .unknown
        }
    }
}

enum CatalogFirstDay {

    /// 2020-01-01T00:00:00Z: no catalog of this app is older.
    static let earliest: Int64 = 1_577_836_800

    /// `seconds` when it is not before any catalog of this app (the lower
    /// bound only: what a held payload may keep).
    static func plausible(_ seconds: Int64?) -> Int64? {
        guard let seconds, seconds >= earliest else { return nil }
        return seconds
    }

    /// `seconds` when it is a day this catalog could have recorded by `now`
    /// (what a `files` row may be given).
    static func known(_ seconds: Int64?, now: Int64) -> Int64? {
        guard let seconds = plausible(seconds), seconds <= now else { return nil }
        return seconds
    }

    /// Whole unix seconds of a record's date (the DDL's unit).
    static func seconds(_ date: Date?) -> Int64? {
        guard let interval = date?.timeIntervalSince1970, interval.isFinite,
              interval > -9.0e18, interval < 9.0e18 else { return nil }
        return Int64(interval.rounded(.down))
    }

    /// Only this key of a held payload is read, and on its own: whatever
    /// else the payload holds, and whatever shape the value has.
    private struct HeldDay: Decodable {
        var firstCataloguedAt: CatalogJSONValue?
    }

    /// The day a held payload says (its ISO-8601 text, as the one record
    /// encoder writes dates); nil = it says none, or nothing that is a day.
    static func heldDay(json: String) -> Int64? {
        guard let held = try? JSONDecoder().decode(HeldDay.self, from: Data(json.utf8)),
              let text = held.firstCataloguedAt?.stringValue else { return nil }
        return plausible(CatalogJSONDate.parse(text))
    }

    /// What the rows a record replaces say, taken together.
    enum Inherited: Equatable {
        /// The store holds none of them: the record replaces nothing.
        case nothing
        /// At least one is in the store with no day on record.
        case unknown
        /// The earliest day among them.
        case day(Int64)
    }

    static func inherited(_ evidence: [CatalogRow.FirstDayEvidence]) -> Inherited {
        var earliest: Int64?
        for one in evidence {
            let day: Int64?
            switch one {
            case .row(let cataloguedAt): day = plausible(cataloguedAt)
            case .held(let json): day = heldDay(json: json)
            }
            guard let day else { return .unknown }
            earliest = min(earliest ?? day, day)
        }
        return earliest.map(Inherited.day) ?? .nothing
    }

    /// The rule in the header, for a record with NO `files` row: the day
    /// its payload keeps. `held`: nil = no payload; `.some(nil)` = a payload
    /// with no day. `inherited`: asked only when there is no payload.
    static func evidence(held: Int64??, now: Int64, inherited: () throws -> Inherited) rethrows -> Int64? {
        if let held { return held }
        switch try inherited() {
        case .nothing: return now
        case .unknown: return nil
        case .day(let day): return day
        }
    }
}

extension CatalogCommitBody {

    /// record id → the ids the plan says it replaces (the plan's relation,
    /// inverted; a relation counts whether or not its purge is in the plan).
    static func predecessors(_ replacements: [UUID: UUID]) -> [UUID: [UUID]] {
        var out: [UUID: [UUID]] = [:]
        for (old, new) in replacements where old != new { out[new, default: []].append(old) }
        return out
    }

    /// The first-day evidence for `item`'s record, which has no `files`
    /// row: what its held payload keeps (not yet judged against `now`).
    func firstDayEvidence(of item: CatalogCommit.Item) throws -> Int64? {
        let held = try tx.pendingRowJSON(id: item.id.uuidString).map { CatalogFirstDay.heldDay(json: $0) }
        return try CatalogFirstDay.evidence(held: held, now: plan.now) {
            let replaced = predecessors[item.id] ?? []
            return CatalogFirstDay.inherited(try replaced.compactMap { try tx.firstDayEvidence(id: $0.uuidString) })
        }
    }

    /// `result` telling the app the day the store holds, when the snapshot
    /// did not carry exactly that — with the fingerprint the record will
    /// have once it adopts it (so the adoption is not a change to send).
    func adopting(_ day: Int64?, for item: CatalogCommit.Item, into result: CatalogCommit.RowResult) -> CatalogCommit.RowResult {
        let carried = item.snapshot.firstCataloguedAt
        let agrees = carried == nil ? day == nil : (day != nil && CatalogFirstDay.seconds(carried) == day)
        guard !agrees else { return result }
        var result = result
        let adopted = CatalogCommit.FirstDay(day)
        result.adoptedFirstCatalogued = adopted
        result.fingerprint = CatalogChangeDetector.fingerprint(item.snapshot.settingFirstCatalogued(adopted.date))
        return result
    }
}
