import SwiftUI
import TVCore

struct CacheSettingsView: View {
    @State private var summary = MediaCache.shared.summary()
    @State private var confirmsClear = false
    @State private var clearing = false
    @State private var pluginBytes: Int64 = 0
    @State private var confirmsPlugins = false
    @State private var clearingPlugins = false
    var body: some View {
        SettingsPage(title: L10n.text("Local Cache"), symbol: "internaldrive", glassCards: true) {
            SettingsGroup(title: L10n.text("Cached Content"), footer: L10n.text("Artwork is kept for 30 days, danmaku for 7 days and episode lists for 6 hours, up to 256 MB. History titles are prioritized. Only the latest 20 successful work address mappings are retained.")) {
                SettingsRow(symbol: "internaldrive", tint: Brand.cyan, title: ByteCountFormatter.string(fromByteCount: Int64(summary.bytes), countStyle: .file))
                SettingsRow(symbol: "photo", tint: .orange, title: L10n.text("Artwork: %lld", summary.artwork))
                SettingsRow(symbol: "text.bubble", tint: .blue, title: L10n.text("Episode danmaku: %lld", summary.danmaku))
                SettingsRow(symbol: "list.bullet", tint: .purple, title: L10n.text("Episode lists: %lld", summary.catalogs))
                SettingsRow(symbol: "link", tint: .gray, title: L10n.text("Recent work mappings: %lld / 20", summary.lookups))
            }
            SettingsGroup(footer: L10n.text("Clears artwork, episode lists, danmaku and address mappings. Playback history, subscriptions, pinned sources and skip settings are kept.")) {
                SettingsActionRow(symbol: "trash", title: L10n.text(clearing ? "Clearing…" : "Clear local cache"), destructive: true) { confirmsClear = true }
                    .disabled(clearing).accessibilityIdentifier("cache.clear")
                    .cacheClearConfirmation(isPresented: $confirmsClear, perform: clearCache)
            }
            pluginCache
        }
        .task {
            summary = await Task.detached { MediaCache.shared.summary() }.value
            pluginBytes = await Task.detached { await PluginCache.bytes() }.value
        }
        #if os(tvOS)
        .cacheClearConfirmation(isPresented: $confirmsClear, perform: clearCache)
        .pluginCacheConfirmation(isPresented: $confirmsPlugins, perform: clearPlugins)
        #endif
    }

    private func clearPlugins() {
        clearingPlugins = true
        Task {
            pluginBytes = await Task.detached { await PluginCache.clear() }.value
            clearingPlugins = false
        }
    }

    /// Downloaded plugin packages, and on the Mac the folders stopped plugin sessions left (#4721, #4890): counted as
    /// Plugins on the storage card, but no page showed or freed them. What `PluginCache` never clears: a running plugin's
    /// files, prepared plugins and plugin profiles (their sign-ins).
    private var pluginCache: some View {
        SettingsGroup(title: L10n.text("Plugin Cache"), footer: L10n.text("Plugin packages downloaded for your sources, and files left by plugins that have stopped. Packages download again when a source next needs them. Running and prepared plugins and sign-ins are kept.")) {
            SettingsRow(symbol: "puzzlepiece.extension", tint: .purple,
                        title: ByteCountFormatter.string(fromByteCount: pluginBytes, countStyle: .file))
            SettingsActionRow(symbol: "trash", title: L10n.text(clearingPlugins ? "Clearing…" : "Clear plugin cache"), destructive: true) { confirmsPlugins = true }
                .disabled(clearingPlugins || pluginBytes == 0).accessibilityIdentifier("cache.clearPlugins")
                #if !os(tvOS)
                .pluginCacheConfirmation(isPresented: $confirmsPlugins, perform: clearPlugins)
                #endif
        }
    }

    private func clearCache() {
        clearing = true
        Task {
            await Task.detached {
                MediaCache.shared.clear(); URLCache.shared.removeAllCachedResponses(); PlaybackRescue.removeLeftoverCopies()
                LocalCacheFiles.clearLegacyComicPageCache(); LocalCacheFiles.clearLegacySongCache()
            }.value
            summary = MediaCache.shared.summary(); clearing = false
        }
    }
}

private extension View {
    /// Asks before clearing the local cache. Off Apple TV it hangs on the button that asked: an iPad shows it as
    /// a popover pointing at its source, and hung on the whole page it pointed at the top edge, under the tab bar,
    /// its title cut off and its message gone (#3609, same failure as #3446).
    func cacheClearConfirmation(isPresented: Binding<Bool>, perform: @escaping () -> Void) -> some View {
        confirmationDialog(L10n.text("Clear all local cached content?"), isPresented: isPresented, titleVisibility: .visible) {
            Button(L10n.text("Clear local cache"), role: .destructive, action: perform)
                .accessibilityIdentifier("cache.confirmClear")
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
    }

    /// Asks before clearing the plugin cache: placed like the local cache's, on its button, and on Apple TV on the page.
    func pluginCacheConfirmation(isPresented: Binding<Bool>, perform: @escaping () -> Void) -> some View {
        confirmationDialog(L10n.text("Clear the plugin cache?"), isPresented: isPresented, titleVisibility: .visible) {
            Button(L10n.text("Clear plugin cache"), role: .destructive, action: perform)
                .accessibilityIdentifier("cache.confirmClearPlugins")
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
    }
}
