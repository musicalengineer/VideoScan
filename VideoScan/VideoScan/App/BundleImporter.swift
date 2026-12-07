// BundleImporter.swift
// The import half of the bundle "whole shebang" feature — extracted verbatim
// from BundleExportImport.swift (refactor 2026-06-25). Says which catalog a
// bundle holds, and safely installs POI folders with iCloud materialization,
// richer-wins conflict resolution, and copy-validate-swap semantics. The
// import-safety invariants (post May-2026 incident) are load-bearing and were
// moved byte-for-byte — see the file-header comment in BundleExportImport.swift.
//
// JSON gone, slice 2b (2026-10-21): the bundle JSON reader (`read` — the
// catalog.json, volumes.json and settings.json decode, and the placeholder
// manifest for a bundle without one) is retired with the JSON merge; a
// catalog.json bundle is refused in words (`bundleImportDecision`). The POI
// install below has no caller until a Restore of catalog.sqlite bundles is
// designed; it and its tests stay for that door.
// (Swift `enum` with only static members ≈ a C++ namespace of free functions.)

import Foundation
import AppKit
import VideoScanCore

// MARK: - Importer

enum BundleImporter {

    /// What catalog a bundle holds — decided from file names (and the small
    /// manifest.json) alone; a v1 (catalog.json) bundle is never decoded.
    enum CatalogKind: Equatable, Sendable {
        /// Bundle v2: a sealed catalog.sqlite; the manifest's generation when readable.
        case sqlite(generation: Int?)
        /// Bundle v1 (before the database switch): catalog.json — refused, never read.
        case legacyJSON
        /// Neither — not a VideoScan backup.
        case none
    }

    /// Which catalog the bundle at `bundleURL` holds. A catalog.sqlite wins
    /// over a stray catalog.json. Reads only manifest.json (small).
    static func catalogKind(of bundleURL: URL) -> CatalogKind {
        let fm = FileManager.default
        if fm.fileExists(atPath: bundleURL.appendingPathComponent(CatalogBackupSeal.databaseFileName).path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = (try? Data(contentsOf: bundleURL.appendingPathComponent("manifest.json")))
                .flatMap { try? decoder.decode(BundleManifest.self, from: $0) }
            return .sqlite(generation: manifest?.catalogDatabase?.generation)
        }
        if fm.fileExists(atPath: bundleURL.appendingPathComponent("catalog.json").path) { return .legacyJSON }
        return .none
    }

    /// Per-POI conflict-resolution timeout for iCloud materialization.
    /// 60s per POI is generous; the typical POI is a few MB of HEIC photos.
    static let iCloudMaterializeTimeoutSeconds: TimeInterval = 60

    // MARK: - Result types

    /// Per-POI installation outcome from `installPOIs`. The caller folds
    /// these into a user-facing alert and an audit log line.
    struct POIInstallResult {
        /// Names that were copied into POIStorage.storeDir (bundle won).
        var installed: [String]
        /// Names where the local copy was preferred (kept untouched).
        var skipped: [(name: String, reason: String)]
        /// Names that errored during materialize/copy/validate.
        var failed: [(name: String, reason: String)]
        /// POIs where identity fields (birthdate, notes, …) from the LOSING
        /// side filled gaps on the winning side — the folder-level winner
        /// stays, but profile-only edits from the loser aren't dropped.
        /// One entry per POI, with the field names that were filled.
        var fieldMerged: [(name: String, fields: [String])]
        /// Per-POI decisions, in bundle-iteration order, suitable for an
        /// audit log line. One string per POI.
        var auditLines: [String]
    }

    // MARK: - Public entry point

    /// Copy the bundle's POI folders into ~/Library/Application Support/
    /// VideoScan/POI/, applying iCloud-aware safe-swap and richer-wins
    /// conflict resolution. The previous implementation destroyed local POIs
    /// when bundle sources were iCloud-evicted — see file-header comment.
    ///
    /// This is `async` because iCloud materialization is a polling wait that
    /// MUST NOT block the main actor. Callers `await` it from a Task.
    ///
    /// `storeDir` / `trashDir` default to the real POI store and the repo
    /// .trash/ — tests point both at temp dirs (same storeOverride pattern
    /// as POIStorage) so they never touch Rick's real profiles.
    ///
    /// `fileManager` does the copy-validate-swap moves and `changes` is where
    /// PeopleStoreChange is posted (GH #550): the app's by default; a test
    /// hands in a FileManager whose swap-in fails and a centre of its own.
    static func installPOIs(from poiFoldersInBundle: [URL],
                            bundleExportedAt: Date,
                            storeDir: URL = POIStorage.storeDir,
                            trashDir: URL? = nil,
                            fileManager: FileManager = .default,
                            changes: NotificationCenter = .default) async -> POIInstallResult {
        var installed: [String] = []
        var skipped: [(String, String)] = []
        var failed: [(String, String)] = []
        var fieldMerged: [(String, [String])] = []
        var auditLines: [String] = []
        // GH #550: true once anything under `storeDir` a reader can see has
        // changed — including a swap that failed half way.
        var storeTouched = false

        for src in poiFoldersInBundle {
            // -- Part 1.A: materialize iCloud-evicted contents --
            //
            // Only relevant if the bundle was opened from iCloud Drive. Local
            // paths skip this step entirely (cheap check). Done before the
            // placement below reads the bundle's profile.json.
            do {
                try await materializeIfUbiquitous(at: src)
            } catch {
                let reason = "iCloud materialize failed: \(error.localizedDescription)"
                failed.append((src.lastPathComponent, reason))
                auditLines.append("[import] POI \(src.lastPathComponent): FAILED — \(reason)")
                continue
            }

            // Where this person lives locally (2026-09-12: folders are keyed
            // by uuid; a bundle may still carry the old name-keyed layout).
            let placement = resolvePlacement(bundleFolder: src, storeDir: storeDir)
            let folderName = placement.label
            if let refusal = placement.refusal {
                failed.append((folderName, refusal))
                auditLines.append("[import] POI \(folderName): REFUSED — \(refusal)")
                continue
            }
            let dest = placement.destination
            let localExists = placement.localExists

            // -- Part 2: conflict resolution --
            let bundleRefCount = countReferencePhotos(under: src)
            let localRefCount = localExists
                ? countReferencePhotos(under: dest)
                : 0
            let bundleMtime = effectiveMTime(of: src, fallback: bundleExportedAt)
            let localMtime: Date? = localExists
                ? effectiveMTime(of: dest, fallback: nil)
                : nil

            let decision = decideWinner(
                bundleRefCount: bundleRefCount,
                localRefCount: localRefCount,
                bundleMtime: bundleMtime,
                localMtime: localMtime,
                localExists: localExists
            )

            let auditPrefix = "[import] POI \(folderName): " +
                "bundle=(\(bundleRefCount) photos, \(formatMTime(bundleMtime))) " +
                "local=(\(localRefCount) photos, \(formatMTime(localMtime)))"

            switch decision {
            case .preferLocal(let reason):
                skipped.append((folderName, reason))
                auditLines.append("\(auditPrefix) → chose LOCAL (\(reason))")
                // -- Part 3: field-level identity merge --
                // The bundle lost the folder, but a profile-only edit
                // (birthdate etc.) on the bundle side must still land.
                // This is the 2026-07-10 data-loss bug: decideWinner is
                // structurally blind to profile.json-only changes.
                if let filled = mergeProfileOnDisk(winnerDir: dest,
                                                   loser: loadProfile(at: src),
                                                   auditLines: &auditLines) {
                    fieldMerged.append((folderName, filled))
                }
                continue
            case .preferBundle(let reason):
                auditLines.append("\(auditPrefix) → chose BUNDLE (\(reason))")
            }

            // Capture the local profile BEFORE the swap moves it to .trash —
            // it's the "loser" in the field merge below.
            let priorLocalProfile = loadProfile(at: dest)

            // -- Part 1.C: copy-then-rename with .trash/ safe-swap + 1.D validate --
            do {
                try safeInstallPOI(src: src, dest: dest, folderName: folderName,
                                   trashDir: trashDir, fileManager: fileManager,
                                   storeTouched: &storeTouched)
                installed.append(folderName)
                // A legacy bundle profile without a uuid adopts the one its
                // folder is now keyed by (the local person's, or a minted
                // one) — written into the installed JSON so the next load
                // does not mint a different one.
                if let adopt = placement.adoptUUID {
                    adoptUUID(adopt, in: dest, auditLines: &auditLines)
                }
                // -- Part 3: field-level identity merge (mirror direction) --
                // Bundle folder won; local-only identity fields survive.
                if let filled = mergeProfileOnDisk(winnerDir: dest,
                                                   loser: priorLocalProfile,
                                                   auditLines: &auditLines) {
                    fieldMerged.append((folderName, filled))
                }
            } catch {
                failed.append((folderName, error.localizedDescription))
                auditLines.append("[import]   ↳ install failed: \(error.localizedDescription)")
            }
        }

        // GH #550: folders were swapped (and profile.json merged) below
        // profile.json's one writer, so say so here — whenever the People
        // folder was touched, not only when a person was installed: a
        // swap-in that failed after the local folder went to the trash has
        // REMOVED a person from the folder.
        if storeTouched || !fieldMerged.isEmpty { PeopleStoreChange.post(to: changes) }
        return POIInstallResult(installed: installed,
                                skipped: skipped,
                                failed: failed,
                                fieldMerged: fieldMerged,
                                auditLines: auditLines)
    }

    // MARK: - Placement: which local folder is this bundle person? (2026-09-12)

    /// Where a bundle POI folder lands and whether a local copy already
    /// exists. Local folders are keyed by uuid; bundles exported before
    /// 2026-09-12 are keyed by sanitized name and their profile.json may
    /// even lack a uuid. Both layouts are accepted:
    ///
    ///   1. bundle profile.json has a uuid and `storeDir/<UUID>/` exists → that.
    ///   2. a legacy `storeDir/<bundle folder name>/` exists and is the same
    ///      person (same uuid, or one side has none) → that folder, in place;
    ///      the next launch's migration moves it to its uuid.
    ///   3. no uuid in the bundle: a local profile with the same canonical
    ///      name → that person's folder (its uuid is adopted).
    ///   4. otherwise a fresh `storeDir/<UUID>/` (bundle uuid, else minted).
    ///
    /// `label` is the human name for results and audit lines (the profile's
    /// name, else the bundle folder name).
    struct Placement: Equatable {
        let destination: URL
        let localExists: Bool
        let label: String
        /// Set when the bundle JSON has no uuid: what the installed
        /// profile.json must be given after the copy.
        let adoptUUID: UUID?
        /// Non-nil when the bundle person cannot be placed safely — a
        /// name-identified bundle folder matches MORE THAN ONE local person
        /// (Richard Jr and Richard Sr). The import records it as failed
        /// with this sentence; nothing is copied or displaced.
        var refusal: String? = nil
    }

    static func resolvePlacement(bundleFolder src: URL, storeDir: URL) -> Placement {
        let fm = FileManager.default
        let bundleFolderName = src.lastPathComponent
        let bundleJSON = rawProfileJSON(at: src)
        let bundleName = bundleJSON?["name"] as? String
        let bundleUUID = (bundleJSON?["uuid"] as? String).flatMap(UUID.init(uuidString:))
        let label = bundleName ?? bundleFolderName

        func uuidIn(_ folder: URL) -> UUID? {
            (rawProfileJSON(at: folder)?["uuid"] as? String).flatMap(UUID.init(uuidString:))
        }
        func exists(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        // 1. uuid folder already local.
        if let bundleUUID {
            let uuidFolder = storeDir.appendingPathComponent(POIStorage.folderName(for: bundleUUID), isDirectory: true)
            if exists(uuidFolder) {
                return Placement(destination: uuidFolder, localExists: true, label: label, adoptUUID: nil)
            }
        }
        // Every local folder whose canonical name is the bundle person's.
        var namesakes: [(folder: URL, uuid: UUID?)] = []
        if let bundleName {
            let key = PersonResolver.normalize(bundleName)
            for folder in POIStorage.poiFolders(in: storeDir) {
                guard let json = rawProfileJSON(at: folder),
                      let name = json["name"] as? String,
                      PersonResolver.normalize(name) == key else { continue }
                namesakes.append((folder, (json["uuid"] as? String).flatMap(UUID.init(uuidString:))))
            }
        }
        func refuse(_ why: String) -> Placement {
            var refused = Placement(destination: src, localExists: false, label: label, adoptUUID: nil)
            refused.refusal = why + " Nothing was copied."
            return refused
        }
        // 2. The bundle profile HAS a uuid: identity is that uuid, full stop.
        //    A same-named local whose uuid is present and different is a
        //    different person (or a machine that minted its own) and is
        //    NEVER merged or overwritten — refused with the fix; a same-named
        //    local with no uuid at all cannot be told apart and is refused
        //    too (codex review of c56bd2bc: name identity applies only when
        //    the incoming profile has no uuid).
        if let bundleUUID {
            if let same = namesakes.first(where: { $0.uuid == bundleUUID }) {
                return Placement(destination: same.folder, localExists: true, label: label, adoptUUID: nil)
            }
            if !namesakes.isEmpty {
                let where_ = namesakes.map { "\($0.folder.lastPathComponent) (\($0.uuid?.uuidString ?? "no uuid"))" }
                    .sorted().joined(separator: ", ")
                return refuse("'\(label)' in the bundle carries uuid \(bundleUUID.uuidString) but the local '\(label)' is \(where_) — a different identity. Not merged: give one of them a distinct short name, or re-export from the same store.")
            }
            return Placement(destination: storeDir.appendingPathComponent(POIStorage.folderName(for: bundleUUID), isDirectory: true),
                             localExists: false, label: label, adoptUUID: nil)
        }
        // 3. No uuid in the bundle (pre-2026-08-28 export): name identity —
        //    the UNIQUE local namesake; two namesakes are refused rather than
        //    picked (codex review 2026-09-12).
        if namesakes.count > 1 {
            let where_ = namesakes.map(\.folder.lastPathComponent).sorted().joined(separator: ", ")
            return refuse("'\(label)' is \(namesakes.count) people here (\(where_)) and the bundle identifies them by name only — export the bundle again from a uuid-keyed store, or give one of them a distinct short name first.")
        }
        if let match = namesakes.first {
            return Placement(destination: match.folder, localExists: true, label: label, adoptUUID: match.uuid)
        }
        // 4. Nobody local by that name and no uuid: a fresh uuid folder.
        let adopt = UUID()
        return Placement(destination: storeDir.appendingPathComponent(POIStorage.folderName(for: adopt), isDirectory: true),
                         localExists: false, label: label, adoptUUID: adopt)
    }

    /// profile.json as a dictionary — tolerant of keys this build does not
    /// know, nil when missing or unreadable.
    private static func rawProfileJSON(at dir: URL) -> [String: Any]? {
        let url = dir.appendingPathComponent("profile.json")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Give an installed legacy profile.json its uuid (dictionary-level so
    /// no key is dropped). A failure is audited, not thrown — the folder is
    /// installed; `POIProfile.load` will persist a uuid on first load anyway.
    private static func adoptUUID(_ id: UUID, in dir: URL, auditLines: inout [String]) {
        guard var json = rawProfileJSON(at: dir) else { return }
        guard json["uuid"] == nil else { return }
        json["uuid"] = id.uuidString
        json["referencePath"] = dir.path
        do {
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: dir.appendingPathComponent("profile.json"), options: .atomic)
            auditLines.append("[import]   ↳ legacy profile given uuid \(id.uuidString)")
        } catch {
            auditLines.append("[import]   ↳ could not write uuid into profile.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Part 1.A: iCloud materialization

    /// If `dir` lives on iCloud Drive, recursively start downloads on any
    /// non-current files and poll until they reach `.current` or we hit the
    /// per-POI timeout. No-op for local files.
    ///
    /// We do this per-POI rather than for the whole bundle so memory and
    /// time stay bounded — only one POI's worth of files are in-flight at
    /// any moment. Worst-case in-memory footprint: a URL list for one POI
    /// (typically <100 entries).
    private static func materializeIfUbiquitous(at dir: URL) async throws {
        let fm = FileManager.default
        guard fm.isUbiquitousItem(at: dir) else { return }

        var pending = beginDownloadingNoncurrentFiles(at: dir, fileManager: fm)
        if pending.isEmpty { return }

        // Poll until every pending file reaches .current, or we exceed the
        // timeout. The poll interval is short enough to feel responsive but
        // not so tight that we burn CPU.
        let deadline = Date().addingTimeInterval(iCloudMaterializeTimeoutSeconds)
        while Date() < deadline {
            var stillPending: [URL] = []
            for url in pending {
                let status = (try? url.resourceValues(
                    forKeys: [.ubiquitousItemDownloadingStatusKey]
                ).ubiquitousItemDownloadingStatus) ?? .notDownloaded
                if status != .current { stillPending.append(url) }
            }
            if stillPending.isEmpty { return }
            pending = stillPending

            // `Task.sleep` is the async equivalent of usleep — releases the
            // thread back to the executor instead of blocking.
            try await Task.sleep(nanoseconds: 250_000_000) // 0.25s
        }

        // Timed out — surface the first still-pending path so the caller
        // logs something useful.
        if let stuck = pending.first {
            throw BundleError.iCloudDownloadTimeout(stuck.path)
        }
    }

    /// `NSDirectoryEnumerator` is synchronous-only in Swift 6. Keeping the
    /// iterator in a synchronous helper prevents it from crossing an async
    /// suspension boundary while retaining the bounded per-POI URL list.
    private static func beginDownloadingNoncurrentFiles(
        at dir: URL,
        fileManager fm: FileManager
    ) -> [URL] {
        guard let it = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey],
            options: []
        ) else { return [] }

        var pending: [URL] = []
        for case let url as URL in it {
            guard
                let vals = try? url.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .ubiquitousItemDownloadingStatusKey
                ]),
                vals.isRegularFile == true
            else { continue }

            if vals.ubiquitousItemDownloadingStatus != .current {
                // Try to start the download — even on a current file this is
                // a cheap no-op.
                try? fm.startDownloadingUbiquitousItem(at: url)
                pending.append(url)
            }
        }
        return pending
    }

    // MARK: - Part 1.C & 1.D: safe-swap install

    /// Copy `src` to a sibling temp dir, validate, then atomically swap into
    /// `dest`. The displaced original is moved to ~/dev/VideoScan/.trash/
    /// rather than rm -rf'd so Rick can recover.
    ///
    /// On any failure between copy and swap, the temp dir is removed and
    /// `dest` is left untouched. This is what was missing before — the old
    /// path destroyed `dest` first and then a no-op copy left an empty hole.
    ///
    /// `storeTouched` is set the moment the People folder a reader sees has
    /// changed: when the existing `dest` has been moved aside, and when the
    /// new one is in place. It stays set if the swap-in then fails.
    private static func safeInstallPOI(src: URL, dest: URL, folderName: String,
                                       trashDir: URL? = nil,
                                       fileManager fm: FileManager = .default,
                                       storeTouched: inout Bool) throws {
        // `<name>.import-<UUID>` — the one spelling POIStorage.poiFolders
        // excludes, so a temp left behind below is never listed as a person.
        let temp = dest.deletingLastPathComponent()
            .appendingPathComponent("\(folderName)\(POIStorage.importStagingMarker)\(UUID().uuidString)",
                                    isDirectory: true)

        // Copy.
        do {
            try fm.copyItem(at: src, to: temp)
        } catch {
            // Make sure we don't leave a half-copied temp around.
            try? fm.removeItem(at: temp)
            throw error
        }

        // Validate.
        do {
            try validatePOIDir(temp)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }

        // Swap. Move-aside (NOT rm -rf) any existing dest, then move temp into place.
        if fm.fileExists(atPath: dest.path) {
            let trashURL = trashTarget(forPOI: folderName, trashDir: trashDir)
            // Under a test host a trash in scratch is deleted with the run: never move a non-scratch folder into
            // it. Gated on the EFFECTIVE destination (Codex 2026-11-23 r2 #4), one decision with POIStorage.
            if POIStorage.testHostRefusesTrashing(source: dest, into: trashURL.deletingLastPathComponent()) {
                throw BundleError.validationFailed("test host: refusing to move \(dest.path) into the test trash — not test scratch")
            }
            try fm.createDirectory(at: trashURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            do {
                try fm.moveItem(at: dest, to: trashURL)
            } catch {
                // If we can't move the existing dest aside, ABORT — don't
                // proceed to wipe it. Leave temp around so a human can
                // inspect it.
                throw BundleError.validationFailed(
                    "could not move existing POI aside to \(trashURL.path): \(error.localizedDescription)"
                )
            }
            storeTouched = true     // the person is out of the People folder
        }
        do {
            try fm.moveItem(at: temp, to: dest)
            storeTouched = true
        } catch {
            // Catastrophic but recoverable: temp still exists at its sibling
            // path; the prior dest is in .trash/. Surface both paths in the
            // error so Rick can recover by hand if needed.
            throw BundleError.validationFailed(
                "swap-in failed; temp left at \(temp.path): \(error.localizedDescription)"
            )
        }
    }

    /// Validate a freshly-copied POI directory before swapping it into place.
    /// Requires profile.json to exist, be non-empty, and decode as POIProfile.
    /// Reference photo count is NOT required (>= 0 is fine) — the structure
    /// just needs to be intact.
    private static func validatePOIDir(_ dir: URL) throws {
        let fm = FileManager.default
        let profileURL = dir.appendingPathComponent("profile.json")
        guard fm.fileExists(atPath: profileURL.path) else {
            throw BundleError.validationFailed("profile.json missing after copy")
        }
        let data: Data
        do {
            data = try Data(contentsOf: profileURL)
        } catch {
            throw BundleError.validationFailed("profile.json unreadable: \(error.localizedDescription)")
        }
        guard !data.isEmpty else {
            throw BundleError.validationFailed("profile.json is empty (likely iCloud-evicted)")
        }
        do {
            _ = try JSONDecoder().decode(POIProfile.self, from: data)
        } catch {
            throw BundleError.validationFailed("profile.json failed to decode: \(error.localizedDescription)")
        }
        // Reference photo count >= 0 is implicit; we don't require any photos.
    }

    /// Build a unique target inside the project-local .trash/ for the
    /// displaced POI dir. Format: ~/dev/VideoScan/.trash/POI-<name>-<isoTimestamp>/
    /// Tests pass an explicit `trashDir` so displaced fixtures stay in temp.
    private static func trashTarget(forPOI folderName: String,
                                    trashDir: URL? = nil) -> URL {
        // One definition of the POI trash (the same path in production; a
        // per-process scratch folder under a test host).
        let root = trashDir ?? POIStorage.trashDir
        let stamp = isoStamp(Date())
        return root
            .appendingPathComponent("POI-\(folderName)-\(stamp)", isDirectory: true)
    }

    // MARK: - Part 3: field-level identity merge

    /// Pure merge decision — easy to unit-test independently, mirroring
    /// `decideWinner`. Fills nil/empty identity fields on the WINNING
    /// profile with non-nil/non-empty values from the LOSING profile.
    /// When both sides have a value and they differ, the winner's value is
    /// kept — no silent overwrite. Returns the merged profile plus the
    /// names of fields that were filled (empty ⇒ nothing changed).
    ///
    /// Merge set = person-identity metadata only: birthdate, deathdate,
    /// sex, hairColor, eyeColor, identityNotes, notes, aliases. These are
    /// hand-entered facts about the PERSON that live solely in profile.json
    /// — exactly what `decideWinner`'s photo-count/mtime heuristic is blind
    /// to (the 2026-07-10 lost-birthdates bug). Deliberately EXCLUDED:
    /// engine/thresholds/largestFaceOnly (tuning tied to each machine's
    /// photo set), referencePath/coverImageFilename/coverCrop*/rejectedFiles
    /// (tied to the winning folder's actual files), and sortOrder (per-Mac
    /// gallery layout). All of those also have non-nil defaults, so "unset"
    /// isn't even distinguishable from "chosen".
    static func mergeIdentityFields(winner: POIProfile,
                                    loser: POIProfile) -> (merged: POIProfile, filled: [String]) {
        var merged = winner
        var filled: [String] = []

        // Optional fields: nil ⇒ unset. (≈ a C++ std::optional value_or
        // pull from the loser, recorded by name for the audit trail.)
        func fill<T>(_ keyPath: WritableKeyPath<POIProfile, T?>, _ name: String) {
            if merged[keyPath: keyPath] == nil, let v = loser[keyPath: keyPath] {
                merged[keyPath: keyPath] = v
                filled.append(name)
            }
        }
        fill(\.birthdate, "birthdate")
        fill(\.deathdate, "deathdate")
        fill(\.sex, "sex")
        fill(\.hairColor, "hairColor")
        fill(\.eyeColor, "eyeColor")

        // String-ish fields: empty ⇒ unset (identityNotes is Optional but a
        // "" is just as unset as nil; notes/aliases default to ""/[]).
        if (merged.identityNotes ?? "").isEmpty,
           let v = loser.identityNotes, !v.isEmpty {
            merged.identityNotes = v
            filled.append("identityNotes")
        }
        if merged.notes.isEmpty, !loser.notes.isEmpty {
            merged.notes = loser.notes
            filled.append("notes")
        }
        if merged.aliases.isEmpty, !loser.aliases.isEmpty {
            merged.aliases = loser.aliases
            filled.append("aliases")
        }
        return (merged, filled)
    }

    /// Load a POI folder's profile.json. Returns nil when missing/undecodable
    /// — that just means "nothing to merge from/into", not an error (the
    /// folder-level install already validated the winner's structure).
    private static func loadProfile(at dir: URL) -> POIProfile? {
        let url = dir.appendingPathComponent("profile.json")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(POIProfile.self, from: data)
    }

    /// Disk shim around the pure merge: reads the winner's profile.json at
    /// `winnerDir`, merges the loser's identity fields in, and writes the
    /// result back (plain JSONEncoder — same Double-timestamp encoding the
    /// rest of the POI store uses). Returns the filled field names, or nil
    /// when there was nothing to fill / no loser profile. A write failure is
    /// surfaced in `auditLines` and reported as no-merge rather than thrown —
    /// the folder install itself already succeeded.
    private static func mergeProfileOnDisk(winnerDir: URL,
                                           loser: POIProfile?,
                                           auditLines: inout [String]) -> [String]? {
        guard let loser else { return nil }
        guard let winner = loadProfile(at: winnerDir) else { return nil }
        let (merged, filled) = mergeIdentityFields(winner: winner, loser: loser)
        guard !filled.isEmpty else { return nil }
        do {
            let data = try JSONEncoder().encode(merged)
            try data.write(to: winnerDir.appendingPathComponent("profile.json"),
                           options: .atomic)
            auditLines.append("[import]   ↳ filled missing detail(s) from the other side: " +
                              filled.joined(separator: ", "))
            return filled
        } catch {
            auditLines.append("[import]   ↳ field merge write FAILED (folder kept as-is): " +
                              error.localizedDescription)
            return nil
        }
    }

    // MARK: - Part 2: conflict resolution

    enum Decision {
        case preferLocal(reason: String)
        case preferBundle(reason: String)
    }

    /// Pure decision function — easy to unit-test independently.
    /// (internal, not fileprivate, so @testable tests can pin it.)
    static func decideWinner(bundleRefCount: Int,
                             localRefCount: Int,
                             bundleMtime: Date?,
                             localMtime: Date?,
                             localExists: Bool) -> Decision {
        // Fast path: nothing local → bundle always wins.
        if !localExists {
            return .preferBundle(reason: "no local copy")
        }

        // Photo-count comparison is the primary signal because "newer" via
        // mtime is too easy to spoof by an accidental touch / iCloud sync
        // metadata change. More data wins.
        if bundleRefCount > localRefCount {
            return .preferBundle(reason: "more reference photos (\(bundleRefCount) > \(localRefCount))")
        }
        if localRefCount > bundleRefCount {
            return .preferLocal(reason: "local has more reference photos (\(localRefCount) > \(bundleRefCount))")
        }

        // Tie on count — mtime decides, with bundle winning a true tie.
        let bm = bundleMtime ?? .distantPast
        let lm = localMtime ?? .distantPast
        if bm > lm {
            return .preferBundle(reason: "equal photo count, bundle is newer")
        }
        if lm > bm {
            return .preferLocal(reason: "equal photo count, local is newer")
        }
        return .preferBundle(reason: "equal photo count and mtime; bundle wins by default")
    }

    /// Recursively count reference photos under `dir`. Used by conflict
    /// resolution and as a smoke-test for "did the iCloud download actually
    /// produce real files."
    private static func countReferencePhotos(under dir: URL) -> Int {
        let fm = FileManager.default
        guard let it = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return 0 }
        var count = 0
        for case let url as URL in it {
            guard referencePhotoExts.contains(url.pathExtension.lowercased()) else { continue }
            // Require non-zero size — an iCloud placeholder is technically a
            // file but it's a 0-byte stub.
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true, (vals?.fileSize ?? 0) > 0 {
                count += 1
            }
        }
        return count
    }

    /// Pick the most-recent mtime under `dir`. We use the max of mtimes
    /// across the whole subtree — that captures "this POI was last
    /// meaningfully touched at T" better than the folder's own mtime, which
    /// is just last-directory-mutation.
    ///
    /// Returns `fallback` if the directory exists but no usable mtimes can
    /// be read. Returns nil only if `fallback` is also nil.
    private static func effectiveMTime(of dir: URL, fallback: Date?) -> Date? {
        let fm = FileManager.default
        guard let it = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return fallback }
        var best: Date? = nil
        for case let url as URL in it {
            if let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate {
                if best == nil || d > best! { best = d }
            }
        }
        return best ?? fallback
    }

    private static func formatMTime(_ d: Date?) -> String {
        guard let d else { return "n/a" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    private static func isoStamp(_ d: Date) -> String {
        let f = DateFormatter()
        // Filename-safe: ISO-ish but no colons (which trip the Finder).
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f.string(from: d)
    }
}
