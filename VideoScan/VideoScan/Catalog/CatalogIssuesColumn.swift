// CatalogIssuesColumn.swift
// The Catalog table's "Issues" column (docs/design/issues.md §8.3): a
// coloured dot and the count for each file's content — minor yellow,
// significant orange, broken red; grey when a detector looked and found
// none (a HOLLOW grey when another detector could not check); nothing at all
// for a file nothing has looked at — with the list's
// headline as the tooltip, sortable worst first.
//
// THREE PIECES, each small:
//   * `IssueSortKeyBoard` — one Int per checked content behind a lock, the
//     only thing a sort reads. Written by IssueRunStore alone, when the
//     stored rows of a content change (IssueRunStore.swift, THE CATALOG
//     COLUMN). The app's one store writes the `shared` board.
//   * `VideoRecord.issueSortKey` — the table's sort key path. The linear
//     table sorts with `KeyPathComparator<VideoRecord>` (as every column
//     does), so the key must be a property of the record: it is the board's
//     Int for the record's CURRENT whole-file digest (identity is the
//     digest, rule 6 — a byte copy sorts with its twin). Two dictionary
//     reads a comparison; no JSON, no list, no file, and for the common
//     record shape no allocation (measured, Debug: 100,000 rows sort in
//     about the time the Filename column takes).
//   * `CatalogIssuesCell` — the cell. It observes the store, so a check that
//     finishes while the table is open repaints the visible rows; it builds
//     one `IssueCell` from an O(1) lookup per visible row. NO O(records)
//     work in the body.
//
// TRUTH (rule 1): the dot, the count and the tooltip come from the list the
// Inspector shows for the same record — the store's runs for its digest with
// the record's CURRENT report card (`IssuesSectionModel.currentRuns`). The
// ORDER follows the stored runs alone (one key a content): a report card
// newer than its stored run moves a row's place once a check stores it. When the store does not know what is stored (`isKnown` false) the
// cell is BLANK and says "stored results could not be read": never "not
// checked", never "no issues". A record with no whole-file digest has no
// identity to look up: blank, and the tooltip says to run Full Hashes.
//
// WHY A PROCESS-WIDE BOARD: `KeyPathComparator` reaches a value through the
// record alone — it cannot be handed a store — and `VideoRecord` must not
// gain a field for this (design §6). The board holds no fact that is shown:
// only the ORDER reads it; every shown value is read from the store.
// MEMORY: IssueRunStore.swift states it (≈ 150 bytes a checked content).
//
// (For Rick: the board ≈ a `static std::unordered_map<std::string, int>`
// behind a `std::mutex`; `OSAllocatedUnfairLock` is that mutex, holding the
// map as its protected state so it cannot be touched without the lock.)

import os
import SwiftUI
import VideoScanCore

/// The Catalog column's sort keys: whole-file digest (lowercase) → IssueCell.sortKey.
final class IssueSortKeyBoard: Sendable {

    /// The board the table's key path reads. Only the app's one
    /// IssueRunStore writes it (VideoScanApp's launch); a test that sorts
    /// through `VideoRecord.issueSortKey` hands it to its own store and
    /// empties it afterwards.
    static let shared = IssueSortKeyBoard()

    private let keys = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    /// The key for a content; `notCheckedSortKey` without a digest or a key.
    func key(for digest: String?) -> Int {
        guard let digest, !digest.isEmpty else { return IssueCell.notCheckedSortKey }
        return keys.withLock { $0[digest] } ?? IssueCell.notCheckedSortKey
    }

    /// The key held for exactly this text, or nil. A held key's digest is
    /// canonical (lowercase, 64 hex) by construction: only the store writes
    /// keys, under the digests it stores by.
    func heldKey(for digest: String) -> Int? {
        keys.withLock { $0[digest] }
    }

    /// Lowercase 64-character hex — CatalogRecordDTO.isWholeFileDigest's
    /// rule, written as a loop over the bytes (the sort calls this per
    /// comparison; measured 3× faster than the closure form in a Debug build).
    static func isCanonicalDigest(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard bytes.count == 64 else { return false }
            var index = 0
            while index < 64 {
                let byte = bytes[index]
                guard (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) else { return false }
                index += 1
            }
            return true
        }
    }

    /// Replace every key (the store's projection was replaced).
    func replaceAll(_ fresh: [String: Int]) {
        keys.withLock { $0 = fresh }
    }

    /// One content's key; nil (or the not-checked key) removes it.
    func set(_ key: Int?, for digest: String) {
        keys.withLock { held in
            if let key, key != IssueCell.notCheckedSortKey { held[digest] = key } else { held[digest] = nil }
        }
    }

    var count: Int { keys.withLock { $0.count } }
    var isEmpty: Bool { keys.withLock { $0.isEmpty } }
}

extension VideoRecord {
    /// The Catalog "Issues" column's sort key: worst first, then more
    /// issues first, then none found, then not checked. O(1): the record's
    /// current whole-file digest, looked up on the shared board.
    ///
    /// The record's digest is `CatalogCommit.digest(of:)` — the one rule. That
    /// function allocates (it lowercases), and a sort of 100,000 rows asks
    /// ~3.4 million times, so the common shape is answered without it: with
    /// no archive fixity to disagree and a SHA-256 content fixity covering
    /// the catalogued size, the rule's answer IS the stored digest when that
    /// text is canonical — and nil (not checked) when it is not hex at all.
    /// Anything else (an archive fixity, another size, an upper-case digest)
    /// goes through the rule itself. IssuesColumnTests holds the two equal.
    var issueSortKey: Int {
        let board = IssueSortKeyBoard.shared
        if archiveFixity == nil, let content = contentFixity, content.byteCount == sizeBytes,
           content.algorithm == ContentFixity.sha256 {
            if let key = board.heldKey(for: content.digest) { return key }
            if IssueSortKeyBoard.isCanonicalDigest(content.digest) { return IssueCell.notCheckedSortKey }
        }
        return board.key(for: CatalogCommit.digest(of: self))
    }
}

/// What the cell draws, as plain values (pure; tested).
struct CatalogIssuesCellModel: Equatable {
    var dot: IssueCell.Dot?
    var text: String
    var help: String

    static let unknownHelp = "stored results could not be read"
    static let noDigestHelp = "Not checked yet \u{2014} this file has no whole-file fingerprint (run Full Hashes first)"
    /// The digest policy said the record's fingerprint no longer describes the file (Codex #417-3).
    static let fingerprintChangedHelp = IssuesSectionModel.fingerprintChangedHeadline

    /// `list`: the Inspector's list for the record's digest. `isKnown`: what
    /// the store answers for this content is known (`IssueRunStore.knows`).
    /// `hasDigest`: the record has an identity.
    init(list: IssueList, isKnown: Bool, hasDigest: Bool) {
        // Not known: nothing is shown as a fact — not "not checked", not "no issues", and not the rows
        // read before a reload failed (`IssueRunStore.knows`).
        guard isKnown else {
            self.init(dot: nil, text: "", help: Self.unknownHelp)
            return
        }
        guard hasDigest else {
            self.init(dot: nil, text: "", help: Self.noDigestHelp)
            return
        }
        let cell = IssueCell(list: list)
        self.init(dot: cell.dot, text: cell.text,
                  help: list.headline + (cell.preliminary ? " (\(IssuesSectionModel.preliminaryWord))" : ""))
    }

    /// What the cell shows for one row — the production path (the view calls
    /// exactly this): the store's runs for the record's digest, with the
    /// record's report card as it is now.
    @MainActor
    init(store: IssueRunStore, digest: String?, card: MediaReportCard?, fileSizeBytes: Int64, fingerprintChanged: Bool = false) {
        // A record the digest policy refused shows that, not the old digest's answer (Codex #417-3).
        guard !fingerprintChanged else {
            self.init(dot: nil, text: "", help: Self.fingerprintChangedHelp)
            return
        }
        // The Inspector's own two steps (IssuesSectionView): the stored runs, then the record's CURRENT report card.
        let runs = IssuesSectionModel.currentRuns(stored: store.runs(for: digest), card: card, fileSizeBytes: fileSizeBytes)
        self.init(list: IssueList(runs: runs), isKnown: store.knows(digest), hasDigest: digest != nil)
    }

    init(dot: IssueCell.Dot?, text: String, help: String) {
        self.dot = dot
        self.text = text
        self.help = help
    }

    static func color(_ dot: IssueCell.Dot) -> Color {
        switch dot {
        case .red: IssuesSectionModel.color(.broken) ?? .red
        case .orange: IssuesSectionModel.color(.significant) ?? .orange
        case .yellow: IssuesSectionModel.color(.minor) ?? .yellow
        case .grey, .greyHollow: Color.secondary.opacity(0.4)
        }
    }
}

/// One row's Issues cell.
struct CatalogIssuesCell: View {
    @ObservedObject var store: IssueRunStore
    /// The record's current whole-file digest; nil when it has none.
    let digest: String?
    /// When given, the digest is asked of the record at every redraw, and a
    /// record the digest policy refused shows that (Codex #417-3). O(1).
    var record: VideoRecord?
    /// The record's report card as it is now, and the file's size (the Inspector reads the same two).
    var card: MediaReportCard?
    var fileSizeBytes: Int64 = 0

    var body: some View {
        // O(1): one lookup by digest, one list over that content's few runs.
        let model = CatalogIssuesCellModel(store: store, digest: record.map { store.displayDigest(of: $0) } ?? digest,
                                           card: card, fileSizeBytes: fileSizeBytes,
                                           fingerprintChanged: record.map(store.fingerprintChanged) ?? false)
        HStack(spacing: 4) {
            if let dot = model.dot {
                // Hollow: nothing found by what looked, but a detector could not check (the tooltip names it).
                if dot == .greyHollow {
                    Circle().strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1.5).frame(width: 8, height: 8)
                        .accessibilityLabel("partly checked")
                } else {
                    Circle().fill(CatalogIssuesCellModel.color(dot)).frame(width: 8, height: 8)
                        .accessibilityLabel(dot.rawValue)
                }
            }
            Text(model.text)
                .font(CatalogTableFonts.compact)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(model.help)
        .accessibilityIdentifier("catalog.issues.cell")
    }
}
