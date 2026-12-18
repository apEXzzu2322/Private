import Combine
import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    #if os(macOS)
    case shortcuts
    #endif
    case audioAndCache
    case playback
    case syncSettings
    case autoMix
    case sourceManagement
    case storage
    case sync
    case runLog
    case about
    case licenses
}

/// The settings root: account management in place, everything else one level down.
struct SettingsView: View {
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @ObservedObject private var settings = SettingsManager.shared
    #if os(iOS)
    /// Edit mode for the Form, read by the account cards.
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        // The login sheet hangs off this plain container, not the Form: a sheet on
        // the Form is rebuilt when iOS snapshots the app on the way to the
        // background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
    }

    private var settingsForm: some View {
        SettingsPageForm {
            MusicAccountsSection(presentation: accountsPresentation)

            Section {
                #if os(macOS)
                SettingsPageLink(page: .general, title: "外观", systemImage: "paintbrush")
                SettingsPageLink(page: .shortcuts, title: "快捷键", systemImage: "keyboard")
                #else
                SettingsPageLink(page: .general, title: "通用", systemImage: "gearshape")
                #endif
                // 源管理与通用同组：官方源、自定义源、安装官方源都在这一页，
                // 原「插件」与「自定义源管理」两个入口已完全取代并删除。
                SourceManagementSettingsLink()
                #if os(macOS)
                SettingsPageLink(page: .audioAndCache, title: "音质与缓存", systemImage: "hifispeaker") {
                    Text(settings.usesCellularQuality ? settings.cellularPlaybackQuality.title : settings.wifiPlaybackQuality.title)
                }

                // iOS 音质在播放设置页第二组直接拉出、音效/歌曲过渡进底部胶囊，设置根入口移除；
                // Mac 通用页是外观页，歌曲过渡仍从这里进，功能不丢失。
                AutoMixSettingsLink()
                #endif
            }

            #if os(iOS)
            // 播放设置与通用/源管理平行、不同组。
            Section {
                SettingsPageLink(page: .playback, title: "播放设置", systemImage: "play.circle")
            }

            // 存储空间与同步设置同组，存储在前。
            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsOverviewLink()
            }
            #else
            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsLink()
            }
            #endif

            // 系统信息组：Coda 头部打头，运行日志与关于在内（存储空间已移走）。
            Section("系统信息") {
                SettingsCodaHeader()
                SettingsPageLink(page: .runLog, title: "运行日志", systemImage: "list.bullet.rectangle")
                SettingsPageLink(page: .about, title: "关于", systemImage: "info.circle")
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering.
        .onDisappear { SettingsReordering.shared.target = nil }
    }
}

/// The page behind `Destination.settings(_:)`.
struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .general: GeneralSettingsPage()
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
        case .audioAndCache: AudioAndCacheSettingsPage()
        case .playback: PlaybackSettingsPage()
        case .syncSettings: SyncSettingsOverviewPage()
        case .autoMix: AutoMixSettingsPage()
        case .sourceManagement: SourceManagementView()
        case .storage: StorageSettingsPage()
        case .sync: SyncSettingsPage()
        case .runLog: RunLogView()
        case .about: AboutSettingsPage()
        case .licenses: OpenSourceLicensesView()
        }
    }
}

// MARK: - Root rows

/// A root row that opens a settings page, with an optional state on the trailing side.
struct SettingsPageLink<Status: View>: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                status.foregroundStyle(.secondary)
            }
        }
        .pageFormNavigationRow()
    }
}

extension SettingsPageLink where Status == EmptyView {
    init(page: SettingsPage, title: LocalizedStringKey, systemImage: String) {
        self.init(page: page, title: title, systemImage: systemImage) { EmptyView() }
    }
}

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "歌曲过渡", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.gaplessPlaybackEnabled ? "无缝播放" : (settings.automixEnabled ? "AutoMix" : "已关闭"))
        }
    }
}

/// 同步设置根入口：状态与异常标记同原 iCloud 同步入口。
private struct SyncSettingsOverviewLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .syncSettings, title: "同步设置", systemImage: "arrow.triangle.2.circlepath") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "iCloud 同步", systemImage: "icloud") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

// MARK: - Pages

/// The grouped form shared by the settings root and its pages.
private struct SettingsPageForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
    }
}

/// Names a page above its first section on Mac, where the window hides the
/// navigation title; iOS already shows it in the navigation bar.
struct SettingsPageHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        #if os(macOS)
        Text(title)
        #endif
    }
}

private extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    /// macOS「高级调节」大卡是否打开。状态放在页面一级，大卡浮层才能
    /// 盖满整页从底部升起，而不是锚定在行内原地展开。
    @State private var advancedTuningPresented = false

    var body: some View {
        #if os(macOS)
        SettingsPageForm {
            Section("外观") {
                themePicker
            }
            Section {
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
            }
            StudioTuningSettingsSection(advancedPresented: $advancedTuningPresented)
        }
        .settingsPageTitle("外观")
        .modifier(BottomCapsulePresentation(
            item: advancedItemBinding,
            title: { _ in "高级调节" },
            accessibilityID: { _ in "studioTuningAdvanced" }
        ) { _ in
            StudioTuningAdvancedCard()
        })
        #else
        // 主题/封面菜单弹窗、播放三开关单独拉出。音质/音效/歌曲过渡
        // 已移到播放设置页底部胶囊。封面两开关只在 iPhone 上有效，
        // 入口条件与原封面 Section 一致，iPad 上不出现无效入口。
        SettingsPageForm {
            Section {
                themePicker
                if UIDevice.current.userInterfaceIdiom == .phone {
                    GeneralCoverMenuRow()
                }
            }
            Section {
                Toggle("播放页常亮", isOn: $settings.keepNowPlayingAwake)
                Toggle("与其他应用同播", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Toggle("摇一摇横竖屏", isOn: $settings.shakeToRotate)
                }
            }
        }
        .settingsPageTitle("通用")
        #endif
    }

    /// macOS 高级调节大卡的 Bool 状态适配到胶囊呈现层的 Item? 绑定。
    private var advancedItemBinding: Binding<Bool?> {
        Binding(
            get: { advancedTuningPresented ? true : nil },
            set: { advancedTuningPresented = $0 != nil }
        )
    }

    private var themePicker: some View {
        Picker("主题", selection: $settings.appearance) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
        .pickerStyle(.menu)
        .tint(Theme.accent)
    }
}

/// 播放设置（与通用/源管理平行、不同组）：缓存两项第一组直接拉出，
/// 期望音质（滑杆版）单独第二组直接拉出，音效/歌曲过渡第三组
/// 依次进底部胶囊。音源分段在源管理顶部。
private struct PlaybackSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    /// 当前打开的胶囊，同一时间只开一个。
    @State private var presentedCapsule: GeneralCapsuleKind?
    @State private var soundAdvancedExpanded = false
    /// 胶囊高度只依赖 Studio 开关与混音方式：只订阅这两个发布者
    /// 并去重，胶囊内拖滑杆/拉杆时整页 Form 不跟着重建。
    @State private var studioEnabled = StudioTuningController.shared.enabled
    @State private var autoMixMode = AutoMixPreferences.shared.mode

    var body: some View {
        #if os(iOS)
        SettingsPageForm {
            Section {
                Picker("Wi-Fi 预缓存", selection: $settings.wifiPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
                Picker("移动网络预缓存", selection: $settings.cellularPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
            } footer: {
                Text("播放时按队列顺序提前缓存接下来的歌曲；关闭音频缓存或低电量模式下不触发。")
            }
            // 第二组：期望音质滑杆版直接拉出本页（Wi-Fi/蜂窝双滑杆
            // + 优先全景声），不再进底部胶囊。
            PlaybackQualitySection()
            Section {
                GeneralCapsuleEntryRow(kind: .sound, presented: $presentedCapsule)
                GeneralCapsuleEntryRow(kind: .autoMix, presented: $presentedCapsule)
            }
        }
        .onReceive(StudioTuningController.shared.$enabled.removeDuplicates()) {
            studioEnabled = $0
        }
        .onReceive(AutoMixPreferences.shared.$mode.removeDuplicates()) {
            autoMixMode = $0
        }
        .settingsPageTitle("播放设置")
        .navigationBarBackButtonHidden(presentedCapsule != nil)
        .preference(key: GeneralCapsulePresentedPreferenceKey.self,
                    value: presentedCapsule != nil)
        .modifier(BottomCapsulePresentation(
            item: $presentedCapsule,
            title: { $0.title },
            heightFraction: { kind in
                switch kind {
                case .sound:
                    if !studioEnabled { return 0.32 }
                    return soundAdvancedExpanded ? 0.88 : kind.heightFraction
                case .autoMix:
                    if !settings.automixEnabled { return 0.34 }
                    return autoMixMode == .smart ? 0.88 : 0.66
                default:
                    return kind.heightFraction
                }
            },
            minHeight: { kind in
                switch kind {
                case .sound:
                    if !studioEnabled { return 220 }
                    return soundAdvancedExpanded ? 480 : kind.minHeight
                case .autoMix:
                    if !settings.automixEnabled { return 260 }
                    return autoMixMode == .smart ? 560 : 460
                default:
                    return kind.minHeight
                }
            },
            // 与上面 heightFraction/minHeight 各状态一一对应的全部
            // 档位，预先声明给 detent 集合：展开/收起只切
            // selection 动画过渡高度，不整档替换瞬间跳变。
            detentOptions: { kind in
                switch kind {
                case .sound:
                    // Studio 关 / 开但高级收起 / 高级展开
                    return [(0.32, 220),
                            (kind.heightFraction, kind.minHeight),
                            (0.88, 480)]
                case .autoMix:
                    // AutoMix 关 / 固定淡化 / 智能块
                    return [(0.34, 260), (0.66, 460), (0.88, 560)]
                default:
                    return [(kind.heightFraction, kind.minHeight)]
                }
            },
            accessibilityID: { $0.accessibilityID }
        ) { kind in
            GeneralCapsuleContent(kind: kind, soundAdvancedExpanded: $soundAdvancedExpanded)
        })
        #else
        AudioAndCacheSettingsPage()
        #endif
    }
}

private struct AudioAndCacheSettingsPage: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        SettingsPageForm {
            SettingsPageHeader("音质与缓存")

            Section {
                Picker("Wi-Fi 播放音质", selection: $settings.wifiPlaybackQuality) {
                    ForEach(PlaybackQualityLevel.allCases) { level in
                        Text(level.title).tag(level)
                    }
                }
                Picker("移动网络播放音质", selection: $settings.cellularPlaybackQuality) {
                    ForEach(PlaybackQualityLevel.allCases) { level in
                        Text(level.title).tag(level)
                    }
                }
                Toggle(isOn: $settings.preferSpatialAudio) {
                    Label("优先全景声", systemImage: "headphones")
                }
                .accessibilityIdentifier("preferSpatialAudio")
            } header: {
                Text("播放音质")
            } footer: {
                Text("按当前网络环境自动选择期望音质；音源达不到期望音质时，自动选用可播放的最高音质。")
            }

            #if os(iOS)
            Section {
                Picker("Wi-Fi 预缓存", selection: $settings.wifiPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
                Picker("移动网络预缓存", selection: $settings.cellularPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
            } header: {
                Text("自动预缓存")
            } footer: {
                Text("播放时按队列顺序提前缓存接下来的歌曲；关闭音频缓存或低电量模式下不触发。")
            }
            #endif
        }
        .navigationTitle("音质与缓存")
    }
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("歌曲过渡")
    }
}

private struct StorageSettingsPage: View {
    @StateObject private var model = StorageSpaceModel()
    @State private var pendingDeletion: StorageItem?
    @State private var automaticLimitMB: Int?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        SettingsPageForm {
            // On iPhone the sheet's openDestination closes settings first.
            StorageSpaceSections(model: model, pendingDeletion: $pendingDeletion,
                                 automaticLimitMB: automaticLimitMB) {
                openDestination(.downloaded)
            }
        }
        .storageSpaceHost(model: model, pendingDeletion: $pendingDeletion, automaticLimitMB: $automaticLimitMB)
        .settingsPageTitle("存储空间")
    }
}

/// 同步设置（与通用平行、不同组）：剪贴板四项一组，iCloud 一组
/// （开关 + 同步设置详情入口）。登录两项从账号管理搬来，
/// 插件两项是清单式同步（列表+状态+索引）。
private struct SyncSettingsOverviewPage: View {
    @StateObject private var fileImporter = FilePicker()
    @ObservedObject private var accounts = MusicAccountManager.shared
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var sync = SyncService.shared
    @State private var errorMessage: String?

    var body: some View {
        SettingsPageForm {
            Section("剪贴板") {
                clipboardButton("导出登录数据到剪贴板", systemImage: "square.and.arrow.up") {
                    Platform.copyToPasteboard(string: try accounts.exportLoginData())
                    ToastCenter.shared.show(String(localized: "登录数据已复制到剪贴板"))
                }
                .disabled(accounts.isSwitching)
                clipboardButton("从剪贴板导入登录数据", systemImage: "square.and.arrow.down") {
                    let count = try accounts.importLoginData(Platform.pasteboardString ?? "")
                    Task {
                        if !AccountStore.shared.hasAuthCookie { await aggregate.adoptBase() }
                        await aggregate.refresh(force: true)
                    }
                    ToastCenter.shared.show(count > 0
                        ? String(localized: "已导入 \(count) 个账号，可在列表中启用")
                        : String(localized: "当前账号已登录，无需重复导入"))
                }
                .disabled(accounts.isSwitching)
                clipboardButton("导出插件数据到剪贴板", systemImage: "square.and.arrow.up") {
                    Platform.copyToPasteboard(string: try PluginManager.shared.exportPluginManifest())
                    ToastCenter.shared.show(String(localized: "插件清单已复制到剪贴板"))
                }
                clipboardButton("从剪贴板导入插件数据", systemImage: "square.and.arrow.down") {
                    let result = try PluginManager.shared.importPluginManifest(Platform.pasteboardString ?? "")
                    var message = String(localized: "已应用 \(result.applied) 个插件状态")
                    if result.indexesAdded > 0 {
                        message += String(localized: "，新增 \(result.indexesAdded) 个插件源")
                    }
                    if !result.missing.isEmpty {
                        message += String(localized: "；尚未安装：\(result.missing.joined(separator: "、"))，可在源管理里安装")
                    }
                    ToastCenter.shared.show(message)
                }
            }
            Section("iCloud") {
                SyncToggleRow()
                SettingsPageLink(page: .sync, title: "iCloud 同步设置", systemImage: "icloud") {
                    Text(sync.enabled ? "已开启" : "已关闭")
                }
            }
        }
        .filePickerHost(fileImporter)
        .settingsPageTitle("同步设置")
        .alert("同步操作失败", isPresented: Binding(get: { errorMessage != nil },
                                                     set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func clipboardButton(_ title: LocalizedStringKey, systemImage: String,
                                 action: @escaping () throws -> Void) -> some View {
        Button {
            do { try action() } catch { errorMessage = error.localizedDescription }
        } label: {
            Label(title, systemImage: systemImage)
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SyncSettingsPage: View {
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        SettingsPageForm { SyncSettingsSection() }
            .filePickerHost(fileImporter)
            .settingsPageTitle("iCloud 同步设置")
    }
}

private struct AboutSettingsPage: View {
    @State private var showsDisclaimer = false

    var body: some View {
        SettingsPageForm { AboutSections(showsDisclaimer: $showsDisclaimer) }
            .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            .settingsPageTitle("关于")
    }
}
