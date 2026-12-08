// AudioFingerprintBackfillJob+Words.swift
// ONE SENTENCE: the words the sound-print backfill shows and logs for each
// file's outcome — pure functions of the outcome, so tests pin them and the
// job body stays about scheduling (split out of AudioFingerprintBackfillJob
// for GH #569, when "could not prove there is no sound" joined them).
//
// Every word names its evidence: a "no sound" names the proof (the walked ISO
// header and ffprobe's stream list), a refusal names why nothing was proven,
// and a run ffmpeg failed keeps its exit code and stderr tail.

import Foundation
import VideoScanCore

extension AudioFingerprintBackfillJob {

    nonisolated static let notMeasuredWords =
        "the print carries no loudness measurement (0 landmarks) — not judged silent or heard; retried next run"

    /// The detail row for a stamped print: "12 s of sound · 340 landmarks ·
    /// 3 KB", or for measured silence "3 s, measured silent" (QA P3b — a
    /// silent print is never "N s of sound").
    nonisolated static func fingerprintedWords(_ stamp: AudioFingerprintStamp) -> String {
        if stamp.landmarks == 0 { return "\(seconds(stamp.analyzedSeconds)), measured silent" }
        return "\(seconds(stamp.analyzedSeconds)) of sound · \(stamp.landmarks.formatted()) landmarks · \(MediaBytes.display(Int64(stamp.bytes)))"
    }

    /// The words for a print that heard sound but made no landmark.
    nonisolated static func heardTooLittleWords(analyzedSeconds: Double, audibleSeconds: Int) -> String {
        "heard sound (\(audibleSeconds) audible second\(audibleSeconds == 1 ? "" : "s") of \(seconds(analyzedSeconds))) "
            + "but too little to fingerprint (0 landmarks) — not silent; retried next run"
    }

    /// Zero samples from a row with no audio codec while ffprobe lists sound (Codex #437).
    nonisolated static let decodedNothingWords =
        "could not decode the sound (0 samples) — the file's stream list names sound; retried next run"

    /// No sound and none listed, but no proof there is none (GH #569).
    nonisolated static func absenceUnprovenWords(_ reason: String) -> String {
        "could not prove there is no sound (\(reason)) — not checked; retried next run"
    }

    nonisolated static func decodeGaveNoSamplesWords(codec: String) -> String {
        "could not decode the sound (0 samples) — the header says \(codec) sound is there; retried next run"
    }

    /// The "no sound" words, naming the proof (MediaStreamPresence `.absent`, GH #565/#569).
    nonisolated static let noSoundWords =
        "no sound stream — the file's ISO header walks whole and ffprobe's stream list (packets in every stream) has none; "
        + "the row's header agrees — nothing to fingerprint"

    /// No sound came out and nothing proves there is none: the FAILED words
    /// for the decoder's unsettled endings (pure). `codec` is the row's audio
    /// codec ("" = the row's header names none). nil for any other failure.
    nonisolated static func unsettledWords(_ failure: AudioPCMDecoder.Failure, codec: String) -> String? {
        switch failure {
        case .decodedNothing:
            return codec.isEmpty ? decodedNothingWords : decodeGaveNoSamplesWords(codec: codec)
        case let .decodedNothingUnlisted(reason):
            return codec.isEmpty ? decodedNothingUnlistedWords(reason) : decodeGaveNoSamplesWords(codec: codec)
        case let .absenceUnproven(reason, code, tail):
            guard !codec.isEmpty else { return absenceUnprovenWords(reason) }
            guard code != 0 else { return decodeGaveNoSamplesWords(codec: codec) }
            return "ffmpeg could not decode it (exit \(code)): \(tail.trimmingCharacters(in: .whitespacesAndNewlines)) — "
                + "the header says \(codec) sound is there; ffprobe lists none and cannot prove it (\(reason)); retried next run"
        default:
            return nil
        }
    }

    /// Zero samples and no stream list at all (ffprobe's reason): nothing is
    /// known either way (GH #569 review round 2).
    nonisolated static func decodedNothingUnlistedWords(_ reason: String) -> String {
        "could not decode the sound (0 samples) — ffprobe could not list the file's streams (\(reason)); retried next run"
    }
}
