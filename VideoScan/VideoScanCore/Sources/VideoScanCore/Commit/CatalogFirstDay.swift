// CatalogFirstDay.swift
// The day a record FIRST came into the catalog (GH #476; Rick 2026-11-14:
// "Catalogued is the day the file first came into the catalog; a rescan
// never moves it"). One sentence: the commit door writes
// `files.catalogued_at` once, at the insert, and nothing ever changes it.
//
// Why the door decides. Only the door knows whether an id is new to the
// store; a scan re-stamps `scannedAt` every time, and `pending_rows
// .queued_at` moves with every re-put of a held payload. So the day rides
// in the record itself (`VideoRecord.firstCataloguedAt`, in the snapshot and
// in a held payload) and the door settles it for a record the store has NO
// `files` row for (`settled`):
//
//   the snapshot carries a day     that day — but never LATER than the day
//                                  its own held payload already says;
//   else a held payload exists     the payload's day; a payload with none
//                                  (held before this change) is UNKNOWN —
//                                  never `queued_at`, never "now";
//   else it replaces stored rows   the EARLIEST day of the rows it replaces
//                                  (a rescan re-minted the id — P0
//                                  2026-10-22); any one of them unknown →
//                                  unknown;
//   else                           this commit's `now`: the true first day.
//
// A record that HAS a `files` row is never settled again: the column is what
// it is (no UPDATE names it — CatalogFirstDaySensorTests), and a NULL stays
// NULL (DECISIONS 2026-10-23: never back-filled).
//
// What counts as a day. Evidence is a date this catalog could have recorded:
// 2020-01-01 … the commit's `now`. Anything else — text that is not a date,
// a number, 0, a negative, a day in the future — is UNKNOWN. It is never
// clamped to now: an invented day shown as a fact is worse than none.
//
// Cost: one indexed read for a record that is new or held (its payload);
// at most two more per replaced id, only when the record carries no day and
// has no payload. A record with a `files` row costs nothing extra.
// Measured in CatalogFirstDayScaleTests.
//
// (For Rick: a write-once column. The rule is a pure function over what the
// snapshot says, what the parking lot says and what the replaced rows say;
// `Int64??` below is a three-state value — no payload / payload with no day
// / payload with a day — like `std::optional<std::optional<int64_t>>`.)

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

    /// `seconds` when it is a day this catalog could have recorded by `now`.
    static func known(_ seconds: Int64?, now: Int64) -> Int64? {
        guard let seconds, seconds >= earliest, seconds <= now else { return nil }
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
    static func heldDay(json: String, now: Int64) -> Int64? {
        guard let held = try? JSONDecoder().decode(HeldDay.self, from: Data(json.utf8)),
              let text = held.firstCataloguedAt?.stringValue else { return nil }
        return known(CatalogJSONDate.parse(text), now: now)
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

    static func inherited(_ evidence: [CatalogRow.FirstDayEvidence], now: Int64) -> Inherited {
        var earliest: Int64?
        for one in evidence {
            let day: Int64?
            switch one {
            case .row(let cataloguedAt): day = known(cataloguedAt, now: now)
            case .held(let json): day = heldDay(json: json, now: now)
            }
            guard let day else { return .unknown }
            earliest = min(earliest ?? day, day)
        }
        return earliest.map(Inherited.day) ?? .nothing
    }

    /// The rule in the header, for a record with NO `files` row.
    /// `carried`: the snapshot's own day (nil = it carries none).
    /// `held`: nil = no payload; `.some(nil)` = a payload with no day.
    /// `inherited`: asked only when neither of the two answers.
    static func settled(carried: Int64?, held: Int64??, now: Int64, inherited: () throws -> Inherited) rethrows -> Int64? {
        if let carried {
            guard let mine = known(carried, now: now) else { return nil }
            if case .some(.some(let theirs)) = held { return min(mine, theirs) }
            return mine
        }
        if let held { return held }
        switch try inherited() {
        case .nothing: return now
        case .unknown: return nil
        case .day(let day): return day
        }
    }
}

extension CatalogCommitBody {

    /// The first day of `item`'s record, which has no `files` row.
    func firstDay(of item: CatalogCommit.Item, replacing: [UUID]) throws -> Int64? {
        let held = try tx.pendingRowJSON(id: item.id.uuidString).map { CatalogFirstDay.heldDay(json: $0, now: plan.now) }
        return try CatalogFirstDay.settled(carried: CatalogFirstDay.seconds(item.snapshot.firstCataloguedAt), held: held,
                                           now: plan.now) {
            CatalogFirstDay.inherited(try replacing.compactMap { try tx.firstDayEvidence(id: $0.uuidString) }, now: plan.now)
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
