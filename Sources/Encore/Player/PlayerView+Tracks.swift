import AppKit
import SwiftUI

extension PlayerView {
    // MARK: Remembered languages

    /// mpv `alang` for this title: a language picked for it before, then its original.
    var audioLanguages: String? {
        let asked = foundLanguages ?? request.audioLanguages
        guard let saved = app.watch.trackChoice(for: request.meta.id)?.audio else { return asked }
        return (languageCodes(saved) + [asked].compactMap { $0 }).joined(separator: ",")
    }

    /// The title's original language is still being looked up, and nothing was picked for it
    /// before: the file opens paused under the start cover until `settleLanguage`.
    var languageUnsettled: Bool {
        request.languageLookup != nil && app.watch.trackChoice(for: request.meta.id)?.audio == nil
    }

    /// How long a file that's ready waits for its original language.
    static let languagePatience: Double = 2

    /// The file is open. Starts it at once if its audio leaves nothing to decide; otherwise
    /// waits a moment for the original language, then starts on the best guess and
    /// switches if the answer turns out to be another track.
    func settleLanguage(_ p: MPVController) {
        guard holdingForLanguage, let lookup = request.languageLookup else { return }
        let languages = Set(p.audioTracks.compactMap { $0.lang.flatMap(Self.languageToRemember) })
        let current = p.audioTracks.first { $0.id == p.selectedAudio }?.lang.flatMap(Self.languageToRemember)
        let clear = languages.count <= 1 || (request.meta.isAnimeLike && current == "jpn")
        Task {
            if !clear, let found = await withinTime(Self.languagePatience, fallback: nil, { await lookup.value }) {
                use(found, p)
            }
            guard !tornDown else { return }
            holdingForLanguage = false
            p.setPaused(false)
            guard foundLanguages == nil, let found = await lookup.value else { return }
            use(found, p)
        }
    }

    /// The original language is known: plays its track, unless one was picked meanwhile.
    private func use(_ found: String, _ p: MPVController) {
        guard !tornDown else { return }
        foundLanguages = found
        guard !pickedAudio, let id = Self.audioTrack(for: found, in: p.audioTracks, selected: p.selectedAudio),
              id != p.selectedAudio else { return }
        p.selectAudio(id)
    }

    /// The track to play for a list of languages (first wanted first): the one playing if it
    /// fits, else one that isn't a dub. nil if none of them is in the file.
    nonisolated static func audioTrack(for languages: String, in tracks: [MediaTrack], selected: Int?) -> Int? {
        for wanted in languages.split(separator: ",").compactMap({ languageToRemember(String($0).trimmingCharacters(in: .whitespaces)) }) {
            let fits = tracks.filter { $0.lang.flatMap(languageToRemember) == wanted }
            if let pick = fits.first(where: { $0.id == selected }) ?? fits.first(where: { !$0.isDub }) ?? fits.first { return pick.id }
        }
        return nil
    }

    var subtitlePrefs: [String] {
        app.settings.preferredSubtitleLanguages.split(separator: ",")
            .map { normalizeLang(String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }

    /// The subtitle language picked for this title, if one was (not "off").
    var savedSubtitleLanguage: String? {
        guard let s = app.watch.trackChoice(for: request.meta.id)?.subtitles, s != TrackChoice.off else { return nil }
        return s
    }

    /// Signs & Songs, forced or commentary subtitles rather than the full dialogue.
    static func isPartialSubtitle(_ t: MediaTrack) -> Bool {
        t.isForced || (t.title ?? "").range(of: #"(?i)sign|song|forced|commentary"#, options: .regularExpression) != nil
    }

    /// The audio language picked is remembered for this movie or show, whatever it is: what
    /// would play by itself isn't always known (the original language can be looked up late,
    /// or not at all), and it can differ from one episode's file to the next.
    func rememberAudio(_ id: Int, _ p: MPVController) {
        pickedAudio = true
        guard let lang = p.audioTracks.first(where: { $0.id == id })?.lang,
              let code = Self.languageToRemember(lang) else { return }
        app.watch.setAudioChoice(code, metaId: request.meta.id)
    }

    /// One code per language, "en-US" as "eng": another episode's file may name it differently. nil if untagged.
    nonisolated static func languageToRemember(_ lang: String) -> String? {
        let base = lang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        guard !base.isEmpty, base != "und" else { return nil }
        let code = normalizeLang(base)
        // Files use either of two codes for some languages ("fre" and "fra").
        return ["fre": "fra", "ger": "deu", "chi": "zho", "cmn": "zho", "dut": "nld", "per": "fas", "rum": "ron",
                "gre": "ell", "cze": "ces", "ice": "isl", "may": "msa", "slo": "slk", "tgl": "fil"][code] ?? code
    }

    /// Subtitles other than the usual (another language, or off when they're normally on)
    /// are remembered for this movie or show; going back to the usual forgets it.
    func rememberSubtitles(_ id: Int?, _ p: MPVController) {
        let usual = app.settings.subtitlesOnByDefault ? subtitlePrefs.first : nil
        let value: String?
        if let id {
            guard let lang = p.subtitleTracks.first(where: { $0.id == id })?.lang else { return }
            let code = normalizeLang(lang)
            value = code == usual ? nil : code
        } else {
            value = usual == nil ? nil : TrackChoice.off
        }
        app.watch.setSubtitleChoice(value, metaId: request.meta.id)
    }

    /// Anime releases often flag a "Signs & Songs" track as the English default; prefer
    /// the full-dialogue English track when there is one.
    func refineSubtitleChoice(_ p: MPVController) {
        // Subtitles picked for this title before win over the settings.
        if app.trackChoiceSubtitlesOff(request.meta.id) {
            p.selectSubtitle(nil)
            return
        }
        if let saved = savedSubtitleLanguage {
            let matches = p.subtitleTracks.filter { $0.lang.map(normalizeLang) == saved }
            // Not in the file: the addon's subtitles are tried once they're added.
            if let pick = matches.first(where: { !Self.isPartialSubtitle($0) }) ?? matches.first {
                p.selectSubtitle(pick.id)
            }
            return
        }
        guard app.settings.subtitlesOnByDefault else { return }
        let prefs = subtitlePrefs
        let partial = Self.isPartialSubtitle
        let wanted = p.subtitleTracks.filter { t in t.lang.map { prefs.contains(normalizeLang($0)) } ?? false }
        let current = p.subtitleTracks.first { $0.id == p.selectedSubtitle }
        if let full = wanted.first(where: { !partial($0) }), current == nil || partial(current!) {
            p.selectSubtitle(full.id)
        }
    }
}
