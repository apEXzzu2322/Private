import SwiftUI

// The same library page is used by phone tabs and compact windows.

struct LibraryView: View {
    @Binding var showLogin: Bool
    @Environment(\.openDestination) private var openDestination
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @State private var showSettings = false
    /// 通用页底部胶囊打开中：临时禁用设置 sheet 下滑关闭，
    /// 胶囊下滑只收胶囊。关闭后延迟恢复，防同一次触摸被 sheet 接续。
    @State private var capsulePresented = false
    @State private var sheetDismissDisabled = false

    var phoneLayout = PhonePageLayout()
    private var isPhone: Bool { phoneLayout.isEnabled }

    var body: some View {
        libraryPage
        .textCase(nil)
        .appTabRootNavigationTitle(String(localized: "音乐库"))
        .panelRefresh(key: "ios-library:\(account.sessionRevision):\(account.libraryRevision):\(SidebarResources.playbackRevision)") { force in
            async let saved: Void = AggregateCollections.shared.refresh(force: force)
            await refresh(force: force)
            await saved
        }
        .toolbar {
            if isPhone {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .navigationTitle("设置")
                    .navigationDestination(for: Destination.self) { destination in
                        // Settings only links to its own pages; the rest goes through openDestination below.
                        if case .settings(let page) = destination { SettingsPageView(page: page) }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                showSettings = false
                            }
                        }
                    }
            }
            .modifier(SettingsDestinationRouting { destination in
                showSettings = false
                openDestination(destination)
            })
            .interactiveDismissDisabled(sheetDismissDisabled)
            .onChange(of: showSettings) { shown in
                // 设置关掉后复位，下次打开下滑关闭照常可用。
                if !shown {
                    capsulePresented = false
                    sheetDismissDisabled = false
                }
            }
            .onPreferenceChange(GeneralCapsulePresentedPreferenceKey.self) { presented in
                capsulePresented = presented
                if presented {
                    sheetDismissDisabled = true
                } else {
                    // 等胶囊关闭动画走完、手指抬起再恢复 sheet 下滑关闭。
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        if !capsulePresented { sheetDismissDisabled = false }
                    }
                }
            }
        }
    }

    private func refresh(force: Bool) async {
        // Always refresh the library (which also loads the other platforms'
        // aggregate libraries): returning early for profile-statistics
        // platforms left the aggregate playlist card missing on launch.
        await account.refreshLibrary(force: force)
        if account.provider.supports(.collectionArtists)
            || (isPhone && account.provider.supports(.profileStatistics) && account.authenticatedAccountID != nil) {
            await account.refreshSublists(force: force)
        }
    }

    private var libraryPage: some View {
        let entries = LibraryAccountEntry.enabled
        return ProfileDetailPage(artworkBackdropURL: isPhone ? nil : entries.first?.avatarURL,
                                 usesArtworkBackdrop: !isPhone) {
            // Its own stack, so the title can lift it on phone/compact; same spacing as the page's.
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                // The section spacing, then the account header's top padding.
                AppTabRootTitleHeader(pageGapBelow: Theme.Spacing.section + Theme.Spacing.component)
                accountHeader
                    .padding(.horizontal, phoneLayout.contentInset)
                    .padding(.top, Theme.Spacing.component)
                if !aggregate.providers.isEmpty { AggregateLibrarySections() }
                PlayerClearanceSpacer()
            }
            .appTabRootTitleLift()
        }
    }

    private var accountHeader: some View {
        LibraryAccountHeader(
            entries: LibraryAccountEntry.enabled,
            hasCollections: !aggregate.providers.isEmpty,
            onLogin: { showLogin = true },
            onRecents: { openPhoneShortcut(.recents, requiresLogin: false) },
            onDownloads: { openPhoneShortcut(.downloaded, requiresLogin: false) },
            onCollections: { openPhoneShortcut(.collections, requiresLogin: false) },
            extras: profileExtras
        )
    }

    private func openPhoneShortcut(_ destination: Destination, requiresLogin: Bool = true) {
        if requiresLogin && !account.hasAuthCookie {
            showLogin = true
        } else {
            openDestination(destination)
        }
    }

    private var profileExtras: [LibraryShortcut] {
        [
            LibraryShortcut(title: String(localized: "云盘"), icon: "icloud", isDisabled: !aggregate.hasCloud) {
                openPhoneShortcut(.cloud)
            },
            LibraryShortcut(title: String(localized: "报告"), icon: "chart.pie") {
                openPhoneShortcut(.listeningReport, requiresLogin: false)
            }
        ]
    }
}

/// Hands the settings sheet a navigation action that stays equal across body
/// passes. The router is held here, not as `LibraryView`'s own `@State`:
/// `LibraryView` is a tab root rebuilt on every window body pass, and a fresh
/// reference-typed initial value made each copy differ from the last. The
/// iOS 26 TabView then reconfigured itself on every pass, swapping in a new,
/// still empty mini player accessory, so opening the player found no zoom
/// source and grew it out of the middle of the screen.
private struct SettingsDestinationRouting: ViewModifier {
    let handler: (Destination) -> Void
    @State private var router = DestinationRouter()

    func body(content: Content) -> some View {
        content.environment(\.openDestination, router.action(handler))
    }
}
