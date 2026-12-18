import Foundation

/// Simplified and Traditional Chinese (#1007): subtitles and search are shown in the script the viewer
/// picks. ICU's transforms convert phrases (头发 → 頭髮, 乾杯 → 干杯), about 2 ms for a 10,000-character text.
/// The subtitle style keeps its choice with its other settings (#2725), which is why it is `Codable` too; the raw
/// values are what earlier versions saved.
public enum ChineseScript: String, CaseIterable, Codable, Sendable {
    case original = "", traditional, simplified

    private var transform: StringTransform? {
        switch self {
        case .original: nil
        case .traditional: StringTransform("Hans-Hant")
        case .simplified: StringTransform("Hant-Hans")
        }
    }

    public func convert(_ text: String) -> String {
        guard let transform else { return text }
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    /// Many short texts in one pass (a subtitle track's cues): one transform call is far cheaper
    /// than thousands. A text holding the separator is converted on its own.
    public func convert(_ texts: [String]) -> [String] {
        guard transform != nil, !texts.isEmpty else { return texts }
        let separator: Character = "\u{1E}"
        guard !texts.contains(where: { $0.contains(separator) }) else { return texts.map(convert) }
        let parts = convert(texts.joined(separator: String(separator))).split(separator: separator, omittingEmptySubsequences: false)
        return parts.count == texts.count ? parts.map(String.init) : texts.map(convert)
    }
}
