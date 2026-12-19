import Foundation

/// Styled subtitles (ASS) name their fonts, but a release doesn't always attach them. Where
/// one isn't available, the release's dialogue look was made for a font that isn't there, so
/// its dialogue is drawn like plain Encore Sans captions instead.
enum SubtitleFonts {
    /// The font family in libass's "Using default font family" message, which it logs when a
    /// line's font is neither attached nor installed:
    /// `fontselect: Using default font family: (Noto Sans, 700, 0) -> EncoreSans-Bold, …`
    static func missingFamily(inLog text: String) -> String? {
        guard let start = text.range(of: "Using default font family: ("),
              let end = text.range(of: ") ->", range: start.upperBound..<text.endIndex) else { return nil }
        // The family can hold commas; the weight and slant after it can't.
        let parts = text[start.upperBound..<end.lowerBound].components(separatedBy: ", ")
        guard parts.count >= 3 else { return nil }
        let family = parts.dropLast(2).joined(separator: ", ")
        return family.isEmpty ? nil : family
    }

    /// mpv's sub-ass-style-overrides giving the dialogue styles in `header` (the track's ASS
    /// header) that use a font in `missing` the look of plain captions. Signs and songs
    /// aren't touched: their colors and places belong to the picture.
    static func plainOverrides(header: String, missing: Set<String>, font: String, fontSize: Double) -> String {
        let missing = Set(missing.map(normalized))
        var format: [String] = [], height = 288.0   // libass's own default
        var styles: [String] = []
        for line in header.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...]
            let fields = value.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            switch key {
            case "playresy": if let h = Double(fields[0]), h > 0 { height = h }
            case "format" where format.isEmpty: format = fields.map { $0.lowercased() }
            case "style":
                guard let n = format.firstIndex(of: "name"), let f = format.firstIndex(of: "fontname"),
                      fields.count > max(n, f), missing.contains(normalized(fields[f])),
                      isDialogue(fields[n]) else { continue }
                styles.append(fields[n])
            default: break
            }
        }
        // mpv's sizes are for a 720-high frame; a style's are for the script's own height.
        let unit = height / 720
        func size(_ v: Double) -> String { String(format: "%.2f", v * unit) }
        // Scale is a multiplier here, not the percentage a style line has: 100 draws text a
        // hundred times too big, slowly enough to stall the video.
        let look = [
            "Fontname=\(font)", "Fontsize=\(size(fontSize))", "Bold=0", "Spacing=0", "ScaleX=1", "ScaleY=1",
            "PrimaryColour=&H00FFFFFF", "OutlineColour=&HD9000000", "BackColour=&HB2000000",
            "BorderStyle=1", "Outline=\(size(0.8))", "Shadow=\(size(0.8))",
        ]
        return styles.flatMap { s in look.map { "\(s).\($0)" } }.joined(separator: ",")
    }

    /// Whether a style is for spoken lines, going by the names releases use for them.
    static func isDialogue(_ style: String) -> Bool {
        // A dot or equals sign in the name can't be written in an override.
        guard !style.contains(where: { $0 == "." || $0 == "=" }) else { return false }
        let s = style.lowercased()
        // ("Cart" is cartel, a sign, in Crunchyroll's Spanish tracks.)
        let words = s.replacingOccurrences(of: "subtitle", with: "dialog")
        if s.hasPrefix("cart") || ["sign", "song", "karaoke", "title", "lyric", "credit"].contains(where: words.contains) { return false }
        return ["default", "main", "dialog", "italic", "flashback", "narrat", "thought", "internal", "overlap"].contains(where: words.contains)
            || s == "top" || s == "ontop" || s == "on top"
    }

    /// "@" marks a font used for vertical text; it's the same family.
    private static func normalized(_ family: String) -> String {
        (family.hasPrefix("@") ? String(family.dropFirst()) : family).lowercased()
    }
}
