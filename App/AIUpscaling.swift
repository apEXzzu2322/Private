import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import TVCore

/// What Sharper Picture upscales video with: Apple's own super resolution (VideoToolbox), or Anime4K or Waifu2x, made
/// for drawn pictures (anime, cartoons). Those two run on models downloaded from the CDN the first time they're chosen
/// (`AIUpscaleModels`); until then, Apple's scaler stands in where it can.
enum VideoUpscaler: String, CaseIterable, Identifiable, Sendable {
    case apple, anime4k, waifu2x

    static let key = "videoUpscaler"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: L10n.text("Apple")
        case .anime4k: AIUpscaler.anime4k.title
        case .waifu2x: AIUpscaler.waifu2x.title
        }
    }

    /// Its tag over the seek bar while it upscales (#3646), as players write them: "SR" for Apple's super resolution.
    var tag: String {
        switch self {
        case .apple: "SR"
        case .anime4k: AIUpscaler.anime4k.title
        case .waifu2x: AIUpscaler.waifu2x.title
        }
    }

    var note: String {
        switch self {
        case .apple: L10n.text("Apple's super resolution, good for any video.")
        case .anime4k: L10n.text("Made for anime and cartoons: crisp lines, fast enough for HD video. Downloads a small model the first time.")
        case .waifu2x: L10n.text("The sharpest for anime, and it removes compression noise, but heavy: it upscales videos up to 540p, and Anime4K takes bigger ones. Downloads a model (about 1 MB) the first time.")
        }
    }

    /// The model chains to try, best first; the pipeline moves down the list when the device can't keep up.
    var chains: [[String]] {
        switch self {
        case .apple: []
        case .anime4k: [AIUpscaler.anime4k.videoModels] + (AIUpscaler.anime4k.lighterVideoModels.map { [$0] } ?? [])
        case .waifu2x: [AIUpscaler.waifu2x.videoModels] + VideoUpscaler.anime4k.chains
        }
    }

    /// Every model the choice needs, once each.
    var modelIDs: [String] {
        var seen = Set<String>()
        return chains.flatMap { $0 }.filter { seen.insert($0).inserted }
    }

    /// The choices this device has: Apple's only where its scaler runs.
    static var choices: [VideoUpscaler] {
        (VideoEnhancement.canUpscaleWithApple ? [.apple] : []) + (VideoEnhancement.canUpscaleWithAI ? [.anime4k, .waifu2x] : [])
    }

    static func stored(_ raw: String?) -> VideoUpscaler {
        if let raw, let chosen = VideoUpscaler(rawValue: raw), choices.contains(chosen) { return chosen }
        return choices.first ?? .apple
    }

    static var current: VideoUpscaler { stored(UserDefaults.standard.string(forKey: key)) }

    @MainActor private static var requested: Set<VideoUpscaler> = []

    /// Downloads the choice's models in the background, once per run unless `again` (a Try Again button).
    @MainActor static func download(_ upscaler: VideoUpscaler, again: Bool = false) {
        guard upscaler != .apple, again || requested.insert(upscaler).inserted else { return }
        Task { try? await AIUpscaleModels.shared.prepare(upscaler.modelIDs, retry: true) }
    }
}

/// The player's own Sharper Picture control: Off, or which upscaler (Apple, Anime4K, Waifu2x), the same two settings
/// as Settings › Picture. The pipeline reads them four times a second, so a choice applies to the video playing.
enum PlayerUpscaling {
    /// The upscaler in use; nil when Sharper Picture is off.
    static var current: VideoUpscaler? {
        UserDefaults.standard.bool(forKey: VideoEnhancement.upscaleKey) ? VideoUpscaler.current : nil
    }

    /// A choice of upscaler only where there is more than Apple's: elsewhere the control stays an on/off switch.
    static var offersChoice: Bool { VideoUpscaler.choices.count > 1 }

    @MainActor static func choose(_ upscaler: VideoUpscaler?) {
        if let upscaler {
            UserDefaults.standard.set(upscaler.rawValue, forKey: VideoUpscaler.key)
            // Anime4K and Waifu2x need their models: Apple's scaler stands in until they are here.
            VideoUpscaler.download(upscaler)
        }
        UserDefaults.standard.set(upscaler != nil, forKey: VideoEnhancement.upscaleKey)
    }

    #if canImport(UIKit)
    /// The UIKit players' Picture menu item: a submenu of Off and the upscalers, or the plain switch.
    @MainActor static func menuElement(_ upscale: Binding<Bool>) -> UIMenuElement {
        guard offersChoice else {
            return UIAction(title: L10n.text("Sharper Picture"), state: upscale.wrappedValue ? .on : .off) { _ in upscale.wrappedValue.toggle() }
        }
        let chosen = current
        let off = UIAction(title: L10n.text("Off"), state: chosen == nil ? .on : .off) { _ in choose(nil) }
        let choices = VideoUpscaler.choices.map { upscaler in
            UIAction(title: upscaler.title, state: chosen == upscaler ? .on : .off) { _ in choose(upscaler) }
        }
        return UIMenu(title: L10n.text("Sharper Picture"), subtitle: chosen?.title ?? L10n.text("Off"), image: MenuIcon.uiImage("wand.and.sparkles"),
                      options: .singleSelection, children: [off] + choices)
    }
    #endif
}

/// The SwiftUI players' Sharper Picture item (iPhone and iPad menu, Mac options menu): Off and the upscalers.
struct PlayerUpscalerMenu: View {
    @AppStorage(VideoEnhancement.upscaleKey) private var upscales = false
    @AppStorage(VideoUpscaler.key) private var stored = ""

    var body: some View {
        if PlayerUpscaling.offersChoice {
            let chosen: VideoUpscaler? = upscales ? VideoUpscaler.stored(stored) : nil
            Menu {
                Picker(L10n.text("Sharper Picture"), selection: Binding(get: { chosen }, set: { PlayerUpscaling.choose($0) })) {
                    Text(L10n.text("Off")).tag(VideoUpscaler?.none)
                    ForEach(VideoUpscaler.choices) { Text($0.title).tag(Optional($0)) }
                }
                .pickerStyle(.inline)
            } label: {
                Label {
                    Text(L10n.text("Sharper Picture"))
                    Text(chosen?.title ?? L10n.text("Off"))
                } icon: { MenuIcon.image("wand.and.sparkles") }
            }
        } else {
            Toggle(isOn: $upscales) { Label(L10n.text("Sharper Picture"), menuIcon: "wand.and.sparkles") }
        }
    }
}

/// Where an upscaler's models are: nothing once downloaded, a progress bar while downloading, Try Again after a failure.
struct AIModelStatus: View {
    let ids: [String]
    var body: some View {
        switch AIUpscaleModels.shared.state(of: ids) {
        case .ready:
            EmptyView()
        case .missing:
            Button(L10n.text("Download Model")) { Task { try? await AIUpscaleModels.shared.prepare(ids, retry: true) } }
        case .downloading(let done):
            HStack {
                Text(L10n.text("Downloading Model…")).foregroundStyle(.secondary)
                Spacer()
                ProgressView(value: done).frame(maxWidth: 120)
            }
        case .failed(let message):
            HStack {
                Text(message).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button(L10n.text("Try Again")) { Task { try? await AIUpscaleModels.shared.prepare(ids, retry: true) } }
            }
        }
    }
}

#if !os(tvOS)
/// Settings › Picture, under Sharper Picture: which upscaler (iPhone, iPad, Mac).
struct VideoUpscalerPicker: View {
    @AppStorage(VideoUpscaler.key) private var stored = ""

    var body: some View {
        let current = VideoUpscaler.stored(stored)
        if VideoUpscaler.choices.count > 1 {
            Picker(selection: Binding(get: { current }, set: { stored = $0.rawValue; VideoUpscaler.download($0) })) {
                ForEach(VideoUpscaler.choices) { Text($0.title).tag($0) }
            } label: {
                FormLabel(symbol: "cpu", tint: .purple, title: L10n.text("Upscaler"), subtitle: current.note)
            }
            if current != .apple { AIModelStatus(ids: current.modelIDs) }
        }
    }
}

#endif

#if os(tvOS)
/// Apple TV Settings › Picture, under Sharper Picture: which upscaler. Each press moves to the next choice, as the other
/// TV settings rows do.
struct TVUpscalerRows: View {
    @AppStorage(VideoUpscaler.key) private var video = ""

    static func busy(_ ids: [String]) -> Bool {
        if case .downloading = AIUpscaleModels.shared.state(of: ids) { return true }
        return false
    }

    var body: some View {
        if VideoUpscaler.choices.count > 1 {
            let current = VideoUpscaler.stored(video)
            TVSettingsAction(title: L10n.text("Upscaler"), value: current.title, busy: Self.busy(current.modelIDs)) {
                let choices = VideoUpscaler.choices
                let next = choices[((choices.firstIndex(of: current) ?? 0) + 1) % choices.count]
                video = next.rawValue
                VideoUpscaler.download(next)
            }
        }
    }
}

#endif
