import Combine
import SwiftUI

/// A song waiting for the user to pick where its download comes from.
struct DownloadSourceRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// The sheet a single-song download opens: cached copies (if any), official
/// platform tiers, and collapsible on-demand custom sources.
struct DownloadSourcePicker: View {
    let track: Track
    @StateObject private var search: DownloadSourceSearch
    @ObservedObject private var customSources = CustomSourceStore.shared
    @ObservedObject private var downloadState: TrackDownloadState
    @State private var cachedAudios: [CachedAudioInfo] = []
    @State private var official: [AudioQualityOption] = []
    @State private var officialState = OfficialState.loading
    @State private var expandedSourceIDs: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    private enum OfficialState: Equatable { case loading, loaded, failed(String) }

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track, firstFoundOnly: false))
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var downloadedQualities: Set<AudioQuality> {
        Set(downloadState.downloadedAssets.compactMap { AudioQuality(rawValue: $0.quality) })
    }

    var body: some View {
        let hasSources = customSources.hasEnabledSources
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
                if !cachedAudios.isEmpty {
                    Section {
                        ForEach(cachedAudios, id: \.fileURL) { cached in
                            let alreadyDownloaded = downloadedQualities.contains(cached.quality)
                            Button { saveCached(cached) } label: {
                                QualityOptionRow(
                                    quality: cached.quality,
                                    sizeText: ByteCountFormatter.string(fromByteCount: cached.byteCount, countStyle: .file),
                                    formatText: cached.format.rawValue.uppercased(),
                                    filledBadge: true,
                                    isAvailable: true,
                                    isCurrent: alreadyDownloaded,
                                    badgeText: alreadyDownloaded ? String(localized: "已下载") : nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("已缓存")
                    } footer: {
                        Text("直接保存已缓存的音频文件到本地，无需重新下载或消耗流量。")
                    }
                }
                officialSection
                if hasSources {
                    CustomSourceSections(
                        search: search,
                        expandedSourceIDs: $expandedSourceIDs,
                        bestPin: search.isSearching ? nil : search.bestPin
                    ) { pin, found in
                        download(pin: pin, quality: found.quality)
                    }
                }
            }
            .pageFormRows()
            .pageFormStyle()
            .navigationTitle("选择下载音源")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if hasSources {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: {
                            Label("一键查询", systemImage: "arrow.clockwise")
                        }
                        .disabled(search.isSearching)
                        .help("查询全部第三方音源")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
        #endif
        .task {
            cachedAudios = await DownloadManager.shared.cachedAudioInfos(for: track)
            if hasSources {
                search.prepare()
            }
            await loadOfficial()
        }
        .onDisappear { search.cancel() }
    }

    @ViewBuilder
    private var officialSection: some View {
        Section {
            switch officialState {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取官方音质…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(reason).font(.callout).foregroundStyle(.secondary)
            case .loaded:
                if official.isEmpty {
                    Text("官方音源暂无可下载音质").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(official) { option in
                    let alreadyDownloaded = downloadedQualities.contains(option.quality)
                    Button {
                        download(quality: option.quality, preferOfficial: true)
                    } label: {
                        QualityOptionRow(
                            quality: option.quality,
                            sizeText: option.fileSizeText(duration: track.duration),
                            filledBadge: alreadyDownloaded,
                            isAvailable: true,
                            isCurrent: alreadyDownloaded,
                            badgeText: alreadyDownloaded ? String(localized: "已下载") : nil
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("官方音源 · \(track.provider.name)")
        }
    }

    private func loadOfficial() async {
        officialState = .loading
        official = []
        guard DownloadManager.shared.network.connected else {
            officialState = .failed(String(localized: "没有网络连接"))
            return
        }
        let answer = await PlaybackSourceResolver.official(track)
        guard !Task.isCancelled else { return }
        if let error = answer.error {
            officialState = .failed(PlaybackFailure.describe(error))
            return
        }
        if answer.data?.freeTrialInfo != nil {
            officialState = .failed(String(localized: "仅提供试听片段"))
            return
        }
        guard let rawURL = answer.data?.url, track.playbackURL(rawURL) != nil else {
            if let reason = track.playability(
                privilege: nil,
                isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType
            ).reason {
                officialState = .failed(reason)
            } else if track.platformSong == nil {
                officialState = .failed(NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0))
            } else {
                officialState = .failed(String(localized: "没有返回可下载地址"))
            }
            return
        }
        do {
            let options = AudioQualityOption.unified(try await MusicLibrary.songAudioQualityOptions(id: track.id))
            guard !Task.isCancelled else { return }
            official = options
            officialState = .loaded
        } catch {
            guard !Task.isCancelled else { return }
            officialState = .failed(PlaybackFailure.describe(error))
        }
    }

    private var subtitle: String {
        [track.artistNames, track.album.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func saveCached(_ cached: CachedAudioInfo) {
        let track = track
        dismiss()
        Task { await DownloadManager.shared.saveCachedToDownloads(track: track, quality: cached.quality) }
    }

    private func download(pin: CustomSourcePin? = nil, quality: AudioQuality, preferOfficial: Bool = false) {
        let track = track
        dismiss()
        MeteredDownloadCenter.shared.confirmNetwork(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            Task {
                await DownloadManager.shared.enqueue(
                    track: track,
                    quality: quality.rawValue,
                    allowsMetered: metered,
                    pin: pin,
                    preferOfficial: preferOfficial
                )
            }
        }
    }
}

/// Collapsible custom sources: each script stays collapsed with zero network
/// traffic until expanded (or queried all at once). Available tiers sort first.
struct CustomSourceSections: View {
    @ObservedObject var search: DownloadSourceSearch
    @Binding var expandedSourceIDs: Set<String>
    var bestPin: CustomSourcePin?
    var currentPin: CustomSourcePin?
    let action: (CustomSourcePin, DownloadCandidateResult.Found) -> Void

    var body: some View {
        if !search.sources.isEmpty {
            Section {
                ForEach(search.sources) { source in
                    DisclosureGroup(isExpanded: expansionBinding(for: source.id)) {
                        if !source.hasStarted {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在准备查询…").foregroundStyle(.secondary)
                            }
                        } else if let failure = source.failure {
                            Text(failure).font(.callout).foregroundStyle(.secondary)
                        } else if source.platforms.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在加载音源").foregroundStyle(.secondary)
                            }
                        } else {
                            let entries = source.sortedEntries
                            ForEach(entries, id: \.row.id) { entry in
                                candidateRow(entry.row, platform: entry.platform)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(source.name)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            sourceStatusView(source)
                        }
                        .contentShape(Rectangle())
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    Text("第三方音源")
                    Button {
                        search.start()
                    } label: {
                        HStack(spacing: 4) {
                            if search.isSearching {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption2.weight(.semibold))
                            }
                            Text(search.isSearching ? "查询中…" : "一键查询")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.14), in: Capsule())
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(search.isSearching)
                    .textCase(nil)
                    Spacer(minLength: 0)
                }
            } footer: {
                Text("默认折叠不发起请求，可一键查询全部音源或展开单个音源，有效音质自动排在最前。")
            }
        }
    }

    private func expansionBinding(for sourceID: String) -> Binding<Bool> {
        Binding(
            get: { expandedSourceIDs.contains(sourceID) },
            set: { isExpanded in
                if isExpanded {
                    expandedSourceIDs.insert(sourceID)
                    search.startSource(id: sourceID)
                } else {
                    expandedSourceIDs.remove(sourceID)
                }
            }
        )
    }

    @ViewBuilder
    private func sourceStatusView(_ source: DownloadSourceSearch.Source) -> some View {
        if source.isLoading {
            ProgressView().controlSize(.small)
        } else if !source.hasStarted {
            Text("点击查询")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if source.failure != nil {
            Text("查询失败")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if source.foundCount > 0 {
            Text("\(source.foundCount) 个可用")
                .font(.caption)
                .foregroundStyle(Theme.accent)
        } else {
            Text("暂无可用")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func candidateRow(_ row: DownloadSourceSearch.Row, platform: DownloadSourceSearch.Platform) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        let found: DownloadCandidateResult.Found? = if case .found(let value)? = row.result { value } else { nil }
        let displayQuality = found?.quality ?? requested
        let sizeText = found?.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let formatText = found?.format?.rawValue.uppercased()
        let subtitle: String? = switch row.result {
        case nil:
            String(localized: "\(platform.name) · 正在查询…")
        case .failed(let reason):
            "\(platform.name) · \(reason)"
        case .found:
            platform.name
        }
        return Button { if let found { action(row.pin, found) } } label: {
            QualityOptionRow(
                quality: displayQuality,
                sizeText: sizeText,
                formatText: formatText,
                subtitle: subtitle,
                filledBadge: false,
                isLoading: row.result == nil,
                isAvailable: found != nil,
                isBest: row.pin == bestPin,
                isCurrent: row.pin == currentPin
            )
        }
        .buttonStyle(.plain)
        .disabled(found == nil)
    }
}

/// Download quality row styled with a capsule quality badge, file size, and format.
struct QualityOptionRow: View {
    let quality: AudioQuality
    var sizeText: String? = nil
    var formatText: String? = nil
    var subtitle: String? = nil
    var filledBadge = false
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false
    var badgeText: String? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var qualityLabel: String {
        AudioQualityOption(quality: quality, title: "").badgeText
    }

    private var badgeForeground: Color {
        if filledBadge {
            return colorScheme == .dark ? Color.black.opacity(0.88) : Color.white
        }
        return isAvailable || isLoading ? .primary : .secondary
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(qualityLabel)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(badgeForeground)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .frame(minWidth: 58)
                .background {
                    if filledBadge {
                        Capsule().fill(Color.primary)
                    }
                }
                .overlay {
                    if !filledBadge {
                        Capsule().strokeBorder(
                            Color.primary.opacity(isAvailable || isLoading ? 0.32 : 0.16),
                            lineWidth: 1
                        )
                    }
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let sizeText, !sizeText.isEmpty {
                        Text(sizeText)
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(isAvailable ? .primary : .secondary)
                    }
                    if let formatText, !formatText.isEmpty {
                        Text(formatText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if let badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    } else if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// A source row: title, a detail line, and its state on the trailing edge.
struct SourceOptionLabel: View {
    let title: String
    let detail: String
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false
    var badgeText: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if let badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    } else if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

// MARK: - Inline download menu (now-playing … menu)

/// The single download entry of the now-playing … menu, expanded in
/// place instead of opening `DownloadSourcePicker`: one submenu row
/// for the official source and one per enabled third-party source,
/// each expanding to its quality list; tapping a quality downloads
/// it. Downloaded/active management （查看/暂停/取消/移除） lives in
/// this same submenu below the sources, so the … menu always shows
/// exactly one download row whatever the download state. No
/// cached-copies group.
///
/// Menu-stability rules (a publish while a `UIMenu` is open rebuilds
/// it; a rebuild that changes row count or order scrolls it back to
/// the top, collapses the expanded submenu, or moves a row under
/// the finger):
/// - Third-party queries are explicit: the first row of each
///   source submenu is its 查询/重新查询 button, and only tapping
///   it asks that source. SwiftUI evaluates a nested menu's
///   content when the parent menu is presented on some OS
///   versions and on expansion on others, so a side effect in
///   the content closure either queried every source when the …
///   menu opened or never ran; nothing here queries third-party
///   sources from view evaluation. The official tiers are the
///   one exception: the model asks once when it is created for
///   a track (the … menu opening), so the official submenu is
///   already filled instead of costing an extra tap; re-asking
///   after a failure stays explicit.
/// - Row structure is constant from first presentation: a query row
///   plus reserved placeholder slots (every official tier; at
///   least eight candidate slots per source, growing only if a
///   source declares more). Loading, failure and results replace
///   slot titles/enabled state in place — never the row count —
///   so the open menu never jumps back to the top mid-query.
/// - Rows keep their declared order, frozen in the model's
///   snapshot; results never re-sort (no `sortedEntries` here).
/// - The model publishes one deduplicated snapshot (sources,
///   official tiers, best marker, download management) that
///   ignores querying/loading flags, so the search's per-row
///   start/finish refreshes do not rebuild the open menu. The view
///   observes nothing else.
struct InlineDownloadSourceMenu: View {
    let track: Track
    var title: LocalizedStringKey = "下载"
    /// Label once a copy is downloaded, picked from the model's
    /// snapshot so the row title does not need its own observation
    /// of the download state (whose unrelated flips rebuilt the
    /// open … menu).
    var downloadedTitle: LocalizedStringKey? = nil
    var systemImage = "arrow.down.circle"
    var downloadedSystemImage: String? = nil
    var showsIcon = true
    var onOpenDestination: ((Destination) -> Void)? = nil

    @ObservedObject private var model: InlineDownloadMenuModel
    @Environment(\.openDestination) private var openDestination

    init(track: Track, title: LocalizedStringKey = "下载",
         downloadedTitle: LocalizedStringKey? = nil,
         systemImage: String = "arrow.down.circle",
         downloadedSystemImage: String? = nil, showsIcon: Bool = true,
         onOpenDestination: ((Destination) -> Void)? = nil) {
        self.track = track
        self.title = title
        self.downloadedTitle = downloadedTitle
        self.systemImage = systemImage
        self.downloadedSystemImage = downloadedSystemImage
        self.showsIcon = showsIcon
        self.onOpenDestination = onOpenDestination
        _model = ObservedObject(wrappedValue: InlineDownloadMenuModelCache.shared.model(for: track))
    }

    private var downloadedQualities: Set<AudioQuality> {
        model.snapshot.management.downloadedQualities
    }

    var body: some View {
        Menu {
            officialSubmenu
            ForEach(model.snapshot.sources) { source in
                sourceSubmenu(source)
            }
            managementRows
        } label: {
            let downloaded = model.snapshot.management.isDownloaded
            if showsIcon {
                Label(downloaded ? (downloadedTitle ?? title) : title,
                      systemImage: downloaded
                          ? (downloadedSystemImage ?? systemImage) : systemImage)
            } else {
                Text(downloaded ? (downloadedTitle ?? title) : title)
            }
        }
        .accessibilityIdentifier("inlineDownloadMenu")
    }

    // MARK: Official source

    private var officialSubmenu: some View {
        Menu {
            queryButton(officialQueryTitle, isQuerying: model.snapshot.official == .loading) {
                model.queryOfficial()
            }
            // One reserved slot per tier, in the order loaded
            // options arrive: a tier with no option stays as its
            // own disabled slot instead of vanishing.
            ForEach(AudioQuality.allCases) { quality in
                officialSlot(quality)
            }
        } label: {
            Text("官方音源 · \(track.provider.name)")
        }
    }

    private var officialQueryTitle: String {
        switch model.snapshot.official {
        case .idle: return String(localized: "获取官方音质")
        case .loading: return String(localized: "正在获取官方音质…")
        case .loaded, .failed: return String(localized: "重新获取")
        }
    }

    @ViewBuilder
    private func officialSlot(_ quality: AudioQuality) -> some View {
        let option: AudioQualityOption? = if case .loaded(let options) = model.snapshot.official {
            options.first { $0.quality == quality }
        } else { nil }
        if let option {
            Button {
                MeteredDownloadCenter.shared.downloadFromMenu(
                    track: track, quality: option.quality, preferOfficial: true)
            } label: {
                qualityLabel(officialTitle(option),
                             downloaded: downloadedQualities.contains(option.quality))
            }
        } else {
            // Same element kind as a loaded slot (a disabled
            // Button), so a result landing changes only the
            // title/enabled leaf.
            Button {} label: {
                Text(officialPlaceholderTitle(quality))
            }
            .disabled(true)
        }
    }

    private func officialPlaceholderTitle(_ quality: AudioQuality) -> String {
        let tier = AudioQualityOption.unifiedTitle(quality: quality, provider: track.provider)
        switch model.snapshot.official {
        case .idle: return String(localized: "\(tier) · 待查询")
        case .loading: return String(localized: "\(tier) · 查询中…")
        case .loaded: return String(localized: "\(tier) · 不可用")
        case .failed(let reason):
            // The reason rides the first slot; the rest stay
            // reserved so the count never moves.
            return quality == AudioQuality.allCases.first ? reason : "—"
        }
    }

    private func officialTitle(_ option: AudioQualityOption) -> String {
        var title = AudioQualityOption.unifiedTitle(quality: option.quality, provider: track.provider)
        if let size = option.fileSizeText(duration: track.duration) {
            title += " · \(size)"
        }
        return title
    }

    // MARK: Third-party sources

    private func sourceSubmenu(_ source: InlineDownloadMenuModel.SourceSnapshot) -> some View {
        Menu {
            queryButton(sourceQueryTitle(source), isQuerying: source.isQuerying) {
                model.querySource(id: source.id)
            }
            ForEach(0..<source.slotCount, id: \.self) { index in
                if index < source.rows.count {
                    candidateButton(source.rows[index])
                } else {
                    Button {} label: {
                        Text(sourcePlaceholderTitle(source, index: index))
                    }
                    .disabled(true)
                }
            }
        } label: {
            Text(source.name)
        }
    }

    private func sourceQueryTitle(_ source: InlineDownloadMenuModel.SourceSnapshot) -> String {
        if source.isQuerying { return String(localized: "查询中…") }
        return source.queried
            ? String(localized: "重新查询")
            : String(localized: "查询该音源")
    }

    private func sourcePlaceholderTitle(
        _ source: InlineDownloadMenuModel.SourceSnapshot, index: Int
    ) -> String {
        guard index == source.rows.count else { return "—" }
        if let failure = source.failure { return failure }
        if source.isQuerying { return String(localized: "查询中…") }
        return source.queried
            ? String(localized: "暂无可用音质")
            : String(localized: "待查询")
    }

    private func candidateButton(_ row: InlineDownloadMenuModel.RowSnapshot) -> some View {
        let tier = CustomSourcePin.tokenTitle(row.pin.token)
        let found: DownloadCandidateResult.Found? =
            if case .found(let value)? = row.result { value } else { nil }
        let title: String = switch row.result {
        case .found(let value)?:
            candidateTitle(row: row, tier: tier, found: value,
                           isBest: row.pin == model.snapshot.bestPin)
        case .failed(let reason)?:
            "\(row.platformName) · \(tier)（\(reason)）"
        case nil:
            "\(row.platformName) · \(tier) · 查询中…"
        }
        // Always a Button, disabled until found: a result landing
        // updates this row's title/enabled leaf only.
        return Button {
            guard let found else { return }
            MeteredDownloadCenter.shared.downloadFromMenu(
                track: track, quality: found.quality, pin: row.pin)
        } label: {
            qualityLabel(title, downloaded: found.map { downloadedQualities.contains($0.quality) } ?? false)
        }
        .disabled(found == nil)
    }

    private func candidateTitle(row: InlineDownloadMenuModel.RowSnapshot, tier: String,
                                found: DownloadCandidateResult.Found, isBest: Bool) -> String {
        var title = "\(row.platformName) · \(tier)"
        if let byteCount = found.byteCount {
            title += " · \(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))"
        }
        if let format = found.format {
            title += " · \(format.rawValue.uppercased())"
        }
        if isBest {
            title += String(localized: "（最佳）")
        }
        return title
    }

    @ViewBuilder
    private func qualityLabel(_ title: String, downloaded: Bool) -> some View {
        if downloaded {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    /// The explicit query trigger. Querying must not dismiss the
    /// menu the user is looking at (`menuActionDismissBehavior` is
    /// iOS 16.4+; elsewhere the tap closes the menu, the query
    /// finishes in the background, and reopening shows the same
    /// reserved slots filled in).
    @ViewBuilder
    private func queryButton(_ title: String, isQuerying: Bool,
                             action: @escaping () -> Void) -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            Button(action: action) {
                Label(title, systemImage: "magnifyingglass")
            }
            .disabled(isQuerying)
            .menuActionDismissBehavior(.disabled)
        } else {
            Button(action: action) {
                Label(title, systemImage: "magnifyingglass")
            }
            .disabled(isQuerying)
        }
        #else
        Button(action: action) {
            Label(title, systemImage: "magnifyingglass")
        }
        .disabled(isQuerying)
        #endif
    }

    // MARK: Downloaded / active management

    /// 查看/暂停/取消/移除 for the copies already on the device,
    /// below the sources in this same submenu. Rendered from the
    /// model's deduplicated management snapshot; a job finishing
    /// while the menu is open is the one remaining row-count
    /// change here, and it is a real state transition the user
    /// asked for.
    @ViewBuilder
    private var managementRows: some View {
        let management = model.snapshot.management
        let status = management.status
        let isActive = status.map {
            [DownloadStatus.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains($0)
        } ?? false
        let canResume = management.jobID != nil && status?.canResume == true
        if management.isDownloaded || isActive || canResume {
            Divider()
            if isActive, let jobID = management.jobID {
                if status != .verifying {
                    Button { Task { await DownloadManager.shared.pause(jobID) } } label: {
                        managementLabel("暂停下载", systemImage: "pause")
                    }
                }
                Button(role: .destructive) { Task { await DownloadManager.shared.cancel(jobID) } } label: {
                    managementLabel("取消下载", systemImage: "xmark")
                }
            }
            if management.isDownloaded || canResume {
                Button {
                    if let onOpenDestination { onOpenDestination(.downloaded) }
                    else { openDestination(.downloaded) }
                } label: {
                    managementLabel("查看下载", systemImage: "arrow.down.circle.fill")
                }
            }
            if management.isDownloaded {
                if management.assets.count > 1 {
                    ForEach(management.assets) { asset in
                        let title = String(localized: "移除\(asset.displayQuality)（\(asset.formattedSize)）")
                        Button(role: .destructive) {
                            Task { await DownloadManager.shared.deleteLocalAudio(assetID: asset.id, trackID: track.id) }
                        } label: {
                            managementTextLabel(title, systemImage: "trash")
                        }
                    }
                } else {
                    Button(role: .destructive) {
                        Task { await DownloadManager.shared.deleteLocalAudio(trackID: track.id) }
                    } label: {
                        managementLabel("移除下载", systemImage: "trash")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func managementLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if showsIcon { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }

    @ViewBuilder
    private func managementTextLabel(_ title: String, systemImage: String) -> some View {
        if showsIcon { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }
}


#if os(iOS)
/// 下载 expanding in place inside the custom … menu capsule:
/// one 「下载 ›」 row; expanding lists every source (official and
/// all third-party, no cached-copies group), each source row
/// expands its quality list underneath — height-capped with its
/// own scroll — and picking a quality downloads it. Sources are
/// mutually exclusive. Same model, query triggers and download
/// actions as `InlineDownloadSourceMenu`; only the presentation
/// differs (no UIMenu, so no stacked capsule and no reserved
/// placeholder slots).
struct InlineDownloadSection: View {
    let track: Track
    let expanded: Bool
    let onToggle: () -> Void
    let onDismiss: () -> Void
    var onOpenDestination: ((Destination) -> Void)? = nil

    @ObservedObject private var model: InlineDownloadMenuModel
    @Environment(\.openDestination) private var openDestination
    /// Expanded source: "official" or a source snapshot id.
    @State private var expandedSourceID: String?

    init(track: Track, expanded: Bool,
         onToggle: @escaping () -> Void, onDismiss: @escaping () -> Void,
         onOpenDestination: ((Destination) -> Void)? = nil) {
        self.track = track
        self.expanded = expanded
        self.onToggle = onToggle
        self.onDismiss = onDismiss
        self.onOpenDestination = onOpenDestination
        _model = ObservedObject(wrappedValue: InlineDownloadMenuModelCache.shared.model(for: track))
    }

    private var downloadedQualities: Set<AudioQuality> {
        model.snapshot.management.downloadedQualities
    }

    var body: some View {
        let downloaded = model.snapshot.management.isDownloaded
        InlineMoreMenuRow(
            title: downloaded ? String(localized: "下载…") : String(localized: "下载"),
            systemImage: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle",
            chevron: true, expanded: expanded,
            action: onToggle)
            .accessibilityIdentifier("inlineDownloadMenu")
        if expanded {
            sourceRow(id: "official",
                      title: String(localized: "官方音源 · \(track.provider.name)"))
            if expandedSourceID == "official" {
                qualityList { officialRows }
            }
            ForEach(model.snapshot.sources) { source in
                sourceRow(id: source.id, title: source.name)
                if expandedSourceID == source.id {
                    qualityList { sourceRows(source) }
                }
            }
            managementRows
        }
    }

    private func sourceRow(id: String, title: String) -> some View {
        InlineMoreMenuRow(title: title, chevron: true,
                          expanded: expandedSourceID == id,
                          indent: 38) {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                expandedSourceID = expandedSourceID == id ? nil : id
            }
        }
    }

    /// Quality rows under a source, height-capped and scrolling
    /// internally so a long tier list never stretches the capsule.
    private func qualityList<Rows: View>(
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) { rows() }
        }
        .frame(maxHeight: 220)
    }

    // MARK: Official source

    @ViewBuilder
    private var officialRows: some View {
        InlineMoreMenuRow(title: officialQueryTitle, systemImage: "magnifyingglass",
                          indent: 20,
                          isDisabled: model.snapshot.official == .loading) {
            model.queryOfficial()
        }
        switch model.snapshot.official {
        case .loaded(let options):
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                InlineMoreMenuRow(
                    title: officialTitle(option),
                    checked: downloadedQualities.contains(option.quality),
                    indent: 54) {
                    MeteredDownloadCenter.shared.downloadFromMenu(
                        track: track, quality: option.quality, preferOfficial: true)
                    onDismiss()
                }
            }
        case .idle, .loading:
            statusRow(String(localized: "正在获取官方音质…"))
        case .failed(let reason):
            statusRow(reason)
        }
    }

    private var officialQueryTitle: String {
        switch model.snapshot.official {
        case .idle: return String(localized: "获取官方音质")
        case .loading: return String(localized: "正在获取官方音质…")
        case .loaded, .failed: return String(localized: "重新获取")
        }
    }

    private func officialTitle(_ option: AudioQualityOption) -> String {
        var title = AudioQualityOption.unifiedTitle(quality: option.quality, provider: track.provider)
        if let size = option.fileSizeText(duration: track.duration) {
            title += " · \(size)"
        }
        return title
    }

    // MARK: Third-party sources

    @ViewBuilder
    private func sourceRows(_ source: InlineDownloadMenuModel.SourceSnapshot) -> some View {
        InlineMoreMenuRow(title: sourceQueryTitle(source),
                          systemImage: "magnifyingglass", indent: 20,
                          isDisabled: source.isQuerying) {
            model.querySource(id: source.id)
        }
        if source.rows.isEmpty {
            statusRow(source.failure
                ?? (source.isQuerying
                    ? String(localized: "查询中…")
                    : String(localized: "待查询")))
        } else {
            ForEach(source.rows) { row in
                candidateRow(row)
            }
        }
    }

    private func sourceQueryTitle(_ source: InlineDownloadMenuModel.SourceSnapshot) -> String {
        if source.isQuerying { return String(localized: "查询中…") }
        return source.queried
            ? String(localized: "重新查询")
            : String(localized: "查询该音源")
    }

    private func candidateRow(_ row: InlineDownloadMenuModel.RowSnapshot) -> some View {
        let tier = CustomSourcePin.tokenTitle(row.pin.token)
        let found: DownloadCandidateResult.Found? =
            if case .found(let value)? = row.result { value } else { nil }
        let title: String = switch row.result {
        case .found(let value)?:
            candidateTitle(row: row, tier: tier, found: value,
                           isBest: row.pin == model.snapshot.bestPin)
        case .failed(let reason)?:
            "\(row.platformName) · \(tier)（\(reason)）"
        case nil:
            "\(row.platformName) · \(tier) · 查询中…"
        }
        return InlineMoreMenuRow(
            title: title,
            checked: found.map { downloadedQualities.contains($0.quality) } ?? false,
            indent: 54,
            isDisabled: found == nil) {
            guard let found else { return }
            MeteredDownloadCenter.shared.downloadFromMenu(
                track: track, quality: found.quality, pin: row.pin)
            onDismiss()
        }
    }

    private func candidateTitle(row: InlineDownloadMenuModel.RowSnapshot, tier: String,
                                found: DownloadCandidateResult.Found, isBest: Bool) -> String {
        var title = "\(row.platformName) · \(tier)"
        if let byteCount = found.byteCount {
            title += " · \(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))"
        }
        if let format = found.format {
            title += " · \(format.rawValue.uppercased())"
        }
        if isBest {
            title += String(localized: "（最佳）")
        }
        return title
    }

    private func statusRow(_ title: String) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 70)
            .padding(.vertical, 8)
    }

    // MARK: Downloaded / active management

    @ViewBuilder
    private var managementRows: some View {
        let management = model.snapshot.management
        let status = management.status
        let isActive = status.map {
            [DownloadStatus.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains($0)
        } ?? false
        let canResume = management.jobID != nil && status?.canResume == true
        if management.isDownloaded || isActive || canResume {
            InlineMoreMenuDivider()
            if isActive, let jobID = management.jobID {
                if status != .verifying {
                    InlineMoreMenuRow(title: String(localized: "暂停下载"),
                                      systemImage: "pause", indent: 0) {
                        Task { await DownloadManager.shared.pause(jobID) }
                        onDismiss()
                    }
                }
                InlineMoreMenuRow(title: String(localized: "取消下载"),
                                  systemImage: "xmark",
                                  destructive: true, indent: 0) {
                    Task { await DownloadManager.shared.cancel(jobID) }
                    onDismiss()
                }
            }
            if management.isDownloaded || canResume {
                InlineMoreMenuRow(title: String(localized: "查看下载"),
                                  systemImage: "arrow.down.circle.fill",
                                  indent: 0) {
                    onDismiss()
                    if let onOpenDestination { onOpenDestination(.downloaded) }
                    else { openDestination(.downloaded) }
                }
            }
            if management.isDownloaded {
                if management.assets.count > 1 {
                    ForEach(management.assets) { asset in
                        InlineMoreMenuRow(
                            title: String(localized: "移除\(asset.displayQuality)（\(asset.formattedSize)）"),
                            systemImage: "trash",
                            destructive: true, indent: 0) {
                            Task { await DownloadManager.shared.deleteLocalAudio(assetID: asset.id, trackID: track.id) }
                            onDismiss()
                        }
                    }
                } else {
                    InlineMoreMenuRow(title: String(localized: "移除下载"),
                                      systemImage: "trash",
                                      destructive: true, indent: 0) {
                        Task { await DownloadManager.shared.deleteLocalAudio(trackID: track.id) }
                        onDismiss()
                    }
                }
            }
        }
    }
}
#endif

/// State behind `InlineDownloadSourceMenu`: the official tiers, a
/// frozen-order snapshot of the shared third-party
/// `DownloadSourceSearch` the sheet picker uses, and the download
/// management state — published as one deduplicated snapshot so an
/// open menu rebuilds only when something visible actually
/// changes. Cached outside the view tree (one track at a time) so
/// UIMenu rebuilds while it is open — and closing/reopening it —
/// never restart a query.
@MainActor
final class InlineDownloadMenuModel: ObservableObject {
    enum OfficialState: Equatable {
        case idle, loading, loaded([AudioQualityOption]), failed(String)
    }

    struct RowSnapshot: Equatable, Identifiable {
        let pin: CustomSourcePin
        let platformName: String
        var result: DownloadCandidateResult?
        var id: String { "\(pin.platform)|\(pin.token)" }
    }

    struct SourceSnapshot: Equatable, Identifiable {
        let id: String
        let name: String
        var failure: String?
        /// Declared platform/tier order, frozen once shown: results
        /// update rows in place, never re-sort them.
        var rows: [RowSnapshot] = []
        /// Reserved slots shown for this source (rows plus
        /// placeholders). Only ever grows, and only when the
        /// source declares more rows than were reserved.
        var slotCount: Int = InlineDownloadMenuModel.reservedSlots
        /// The user has asked this source at least once.
        var queried = false
        /// A query the user started is still settling; drives the
        /// query row's title/disabled leaf only.
        var isQuerying = false
    }

    struct ManagementSnapshot: Equatable {
        var isDownloaded = false
        var status: DownloadStatus?
        var jobID: UUID?
        var assets: [TrackDownloadState.DownloadedAsset] = []

        var downloadedQualities: Set<AudioQuality> {
            Set(assets.compactMap { AudioQuality(rawValue: $0.quality) })
        }
    }

    struct Snapshot: Equatable {
        var sources: [SourceSnapshot] = []
        /// The global best pin, but only once its own source has
        /// settled — the marker appears once instead of hopping
        /// between rows as results land.
        var bestPin: CustomSourcePin?
        var official = OfficialState.idle
        var management = ManagementSnapshot()
    }

    /// Candidate slots reserved per source before its declared
    /// rows are known: two platforms of LX's basic four tiers.
    static let reservedSlots = 8

    let track: Track
    /// Cross-platform identity: another platform's same-id song
    /// must never inherit this model's queries or results.
    let identityKey: String
    private let search: DownloadSourceSearch
    @Published private(set) var snapshot = Snapshot()

    private var queriedSourceIDs: Set<String> = []
    private var officialTask: Task<Void, Never>?
    private var subscriptions: [AnyCancellable] = []
    private var isCancelled = false

    init(track: Track) {
        self.track = track
        identityKey = track.identityKey
        search = DownloadSourceSearch(track: track, firstFoundOnly: false)
        snapshot.sources = Self.makeSources(search.sources, queried: [])
        snapshot.bestPin = Self.bestPin(in: snapshot.sources)
        // The search refreshes on every row start/finish and on any
        // playback answer landing; the menu only needs the visible
        // rows. Map to a snapshot that ignores querying/loading
        // flags, drop duplicates, and coalesce bursts, so an open
        // menu rebuilds at most once per visible change batch.
        subscriptions.append(search.$sources
            .map { [weak self] sources in
                Self.makeSources(sources, queried: self?.queriedSourceIDs ?? [])
            }
            .removeDuplicates()
            .throttle(for: .milliseconds(120), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] sources in self?.apply(sources) })
        // Download management through the same deduplicated
        // snapshot: cached/offline flips that change nothing the
        // menu shows never rebuild it.
        let downloadState = DownloadManager.shared.trackState(for: track.id)
        snapshot.management = Self.makeManagement(downloadState.value)
        subscriptions.append(downloadState.$value
            .map { Self.makeManagement($0) }
            .removeDuplicates()
            .sink { [weak self] management in
                guard let self, !isCancelled else { return }
                var next = snapshot
                next.management = management
                publish(next)
            })
        // Official tiers ask themselves once per track, here at
        // model creation (the … menu opening), so expanding the
        // official submenu shows tiers instead of a query button
        // to tap first. The cached model makes reopening the
        // menu free; a failure is re-asked explicitly. Third
        // parties are never asked from here.
        queryOfficial()
    }

    /// Official-tier query: run once automatically at creation,
    /// then explicitly (the submenu's first row) to re-ask after
    /// a result or failure. A query already running is left alone.
    func queryOfficial() {
        guard snapshot.official != .loading else { return }
        var next = snapshot
        next.official = .loading
        publish(next)
        officialTask?.cancel()
        officialTask = Task { [weak self] in
            guard let self else { return }
            await loadOfficial()
        }
    }

    /// Explicit per-source query (that source submenu's first
    /// row): only this source is asked, and only now. Re-asking a
    /// settled source forces transient failures to be retried.
    func querySource(id: String) {
        let alreadyQueried = queriedSourceIDs.contains(id)
        queriedSourceIDs.insert(id)
        // Reflect queried/querying on the query row at once; the
        // search's own refreshes are throttled and flag-blind.
        var next = snapshot
        if let index = next.sources.firstIndex(where: { $0.id == id }) {
            next.sources[index].queried = true
            next.sources[index].isQuerying = true
        }
        publish(next)
        let search = search
        Task { @MainActor in
            search.prepare()
            search.startSource(id: id, force: alreadyQueried)
        }
    }

    func cancel() {
        isCancelled = true
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
        officialTask?.cancel()
        officialTask = nil
        search.cancel()
    }

    // MARK: Snapshot

    private func publish(_ next: Snapshot) {
        if next != snapshot { snapshot = next }
    }

    private func apply(_ sources: [SourceSnapshot]) {
        guard !isCancelled else { return }
        let merged = Self.freezeOrder(of: sources, matching: snapshot.sources)
        var next = snapshot
        next.sources = merged
        next.bestPin = Self.bestPin(in: merged, previous: snapshot.bestPin)
        publish(next)
    }

    /// Visible rows only: no per-row querying flags, whose flips
    /// are not a visible change and must not rebuild an open menu.
    /// `isQuerying` is derived from pending rows of a source the
    /// user asked, so it settles exactly when the last result
    /// lands — a visible change anyway.
    private static func makeSources(
        _ sources: [DownloadSourceSearch.Source], queried: Set<String>
    ) -> [SourceSnapshot] {
        sources.map { source in
            let rows = source.platforms.flatMap { platform in
                platform.rows.map {
                    RowSnapshot(pin: $0.pin, platformName: platform.name,
                                result: Self.visibleResult($0.result))
                }
            }
            let isQueried = queried.contains(source.id)
            return SourceSnapshot(
                id: source.id,
                name: source.name,
                failure: source.failure,
                rows: rows,
                slotCount: max(reservedSlots, rows.count),
                queried: isQueried,
                isQuerying: isQueried && source.failure == nil
                    && (rows.isEmpty || rows.contains { $0.result == nil }))
        }
    }

    /// A result reduced to what the menu shows (tier, size,
    /// format, encrypted for the best ranking): a playback answer
    /// landing with a different elapsed/bitrate for the same row
    /// is not a visible change and must not rebuild the menu.
    private static func visibleResult(
        _ result: DownloadCandidateResult?
    ) -> DownloadCandidateResult? {
        guard case .found(let found)? = result else { return result }
        let visible = DownloadCandidateResult.Found(
            quality: found.quality, format: found.format,
            byteCount: found.byteCount, bitrate: nil, elapsed: 0,
            isEncrypted: found.isEncrypted)
        return .found(visible)
    }

    private static func makeManagement(
        _ value: TrackDownloadState.Value
    ) -> ManagementSnapshot {
        ManagementSnapshot(isDownloaded: value.isDownloaded,
                           status: value.status,
                           jobID: value.jobID,
                           assets: value.downloadedAssets)
    }

    /// Keeps the source/row order and reserved slot count already
    /// on screen when the same set comes back in a different
    /// order; genuinely new sources or rows append in their
    /// declared order, and slots only grow to fit them.
    private static func freezeOrder(of sources: [SourceSnapshot],
                                    matching shown: [SourceSnapshot]) -> [SourceSnapshot] {
        let shownSourceIndex = Dictionary(uniqueKeysWithValues: shown.enumerated().map { ($1.id, $0) })
        let ordered = sources.sorted {
            (shownSourceIndex[$0.id] ?? .max) < (shownSourceIndex[$1.id] ?? .max)
        }
        return ordered.map { source in
            guard let previous = shown.first(where: { $0.id == source.id }) else {
                return source
            }
            var frozen = source
            frozen.slotCount = max(previous.slotCount, source.slotCount)
            // A query the user just started must not be un-asked
            // by a throttled snapshot mapped before it.
            frozen.queried = source.queried || previous.queried
            frozen.isQuerying = source.isQuerying
                || (previous.isQuerying && !source.queried)
            guard !previous.rows.isEmpty else { return frozen }
            let shownRowIndex = Dictionary(uniqueKeysWithValues: previous.rows.enumerated().map { ($1.id, $0) })
            frozen.rows = source.rows.sorted {
                (shownRowIndex[$0.id] ?? .max) < (shownRowIndex[$1.id] ?? .max)
            }
            return frozen
        }
    }

    /// `DownloadSourceSearch.bestPin` over the snapshot. A source
    /// with pending rows cannot take the marker yet, but it must
    /// not veto it either: the old rule returned nil whenever the
    /// partial winner was still settling, so querying another
    /// source (or re-querying the best one) made the marker
    /// vanish until it finished. The best settled source holds
    /// the marker meanwhile, and the previous marker stays while
    /// its row is still found and no settled source beats it.
    private static func bestPin(
        in sources: [SourceSnapshot], previous: CustomSourcePin? = nil
    ) -> CustomSourcePin? {
        func settled(_ source: SourceSnapshot) -> Bool {
            !source.rows.isEmpty && source.rows.allSatisfy { $0.result != nil }
        }
        // Re-querying the marked source: its found row stays, so
        // the marker stays with it instead of hopping to a worse
        // settled source and back when the re-query lands.
        if let previous,
           let owner = sources.first(where: { source in
               source.rows.contains { $0.pin == previous }
           }),
           owner.isQuerying,
           owner.rows.contains(where: { row in
               guard row.pin == previous, case .found? = row.result else { return false }
               return true
           }) {
            return previous
        }
        var best: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)?
        for source in sources where settled(source) {
            for row in source.rows {
                guard case .found(let found)? = row.result else { continue }
                if let current = best {
                    let rank = DownloadSourceSearch.rank(found.quality)
                    let currentRank = DownloadSourceSearch.rank(current.found.quality)
                    let wins = rank != currentRank ? rank > currentRank
                        : found.isEncrypted != current.found.isEncrypted ? !found.isEncrypted
                        : (found.byteCount ?? 0) > (current.found.byteCount ?? 0)
                    if !wins { continue }
                }
                best = (row.pin, found)
            }
        }
        if let best { return best.pin }
        // Nothing settled: keep the marker already on screen
        // while its row still answers; a first partial winner is
        // withheld until its source settles, as before.
        if let previous,
           sources.contains(where: { source in
               source.rows.contains { row in
                   guard row.pin == previous, case .found? = row.result else { return false }
                   return true
               }
           }) {
            return previous
        }
        return nil
    }

    // MARK: Official load

    /// The picker's official-tier load, verbatim in behaviour.
    private func loadOfficial() async {
        func finish(_ state: OfficialState) {
            guard !isCancelled else { return }
            var next = snapshot
            next.official = state
            publish(next)
        }
        guard DownloadManager.shared.network.connected else {
            finish(.failed(String(localized: "没有网络连接")))
            return
        }
        let answer = await PlaybackSourceResolver.official(track)
        guard !Task.isCancelled else { return }
        if let error = answer.error {
            finish(.failed(PlaybackFailure.describe(error)))
            return
        }
        if answer.data?.freeTrialInfo != nil {
            finish(.failed(String(localized: "仅提供试听片段")))
            return
        }
        guard let rawURL = answer.data?.url, track.playbackURL(rawURL) != nil else {
            if let reason = track.playability(
                privilege: nil,
                isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType
            ).reason {
                finish(.failed(reason))
            } else if track.platformSong == nil {
                finish(.failed(NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0)))
            } else {
                finish(.failed(String(localized: "没有返回可下载地址")))
            }
            return
        }
        do {
            let options = AudioQualityOption.unified(try await MusicLibrary.songAudioQualityOptions(id: track.id))
            guard !Task.isCancelled else { return }
            finish(.loaded(options))
        } catch {
            guard !Task.isCancelled else { return }
            finish(.failed(PlaybackFailure.describe(error)))
        }
    }
}

/// Keeps the inline download model for the track the menu was last
/// built for; switching tracks cancels the old track's queries.
/// Identity is `Track.identityKey`, not the bare id: another
/// platform's same-id song gets its own model, never this one's
/// results.
@MainActor
final class InlineDownloadMenuModelCache {
    static let shared = InlineDownloadMenuModelCache()
    private var current: InlineDownloadMenuModel?

    private init() {}

    func model(for track: Track) -> InlineDownloadMenuModel {
        // Also rebuild when the enabled-source set changed since
        // the model was made, so the menu never lists a stale set
        // of sources.
        let enabledIDs = CustomSourceStore.shared.enabledSources.map(\.id)
        // Set, not order: the snapshot's source order is frozen
        // as first shown, so an enabled-list reorder (or the
        // freeze itself) must not rebuild the model — cancelling
        // its queries and dropping the best marker — on every
        // menu evaluation.
        if let current, current.identityKey == track.identityKey,
           Set(current.snapshot.sources.map(\.id)) == Set(enabledIDs) {
            return current
        }
        current?.cancel()
        let model = InlineDownloadMenuModel(track: track)
        current = model
        return model
    }
}
