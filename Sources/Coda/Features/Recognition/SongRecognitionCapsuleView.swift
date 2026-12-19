import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// 听歌识曲胶囊内容：黑白液态玻璃分组卡片、红色波形律动，深浅
/// 双主题跟随系统。呈现走 BottomCapsulePresentation 原生 sheet
/// （与设置同款弹出/下滑关闭），本视图只管内容；下滑关闭或点关闭
/// 都会 onDisappear -> service.stop()，麦克风不常亮。
struct SongRecognitionCapsuleView: View {
    /// 胶囊目标高度（内容实测 + 标题栏），回传给呈现层做
    /// minHeight：聆听态只占内容所需高度，不再固定 0.88 屏高
    /// 留大片底部空白；识别结果/历史展开时随内容长高，超出
    /// 上限后在胶囊内滚动。只影响识曲胶囊，不动共享呈现层。
    @Binding var sheetHeight: CGFloat
    /// 聆听态初始高度估值，实测回传后即被真实内容高度取代。
    static let defaultSheetHeight: CGFloat = 525

    init(sheetHeight: Binding<CGFloat> = .constant(SongRecognitionCapsuleView.defaultSheetHeight)) {
        _sheetHeight = sheetHeight
    }

    @ObservedObject private var service = SongRecognitionService.shared
    @ObservedObject private var history = SongRecognitionHistoryStore.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var showFileImporter = false
    @State private var showHistory = false
    @State private var lyricPhrase = ""
    #if os(iOS)
    @State private var pickedVideoItem: PhotosPickerItem?
    @State private var isLoadingPickedVideo = false
    #endif

    var body: some View {
        VStack(spacing: 16) {
            stageCard
            if case .matched(let primary, let alternates, let hits) = service.phase {
                matchedCard(primary: primary, alternates: alternates, hits: hits)
            }
            optionsRow
            lyricCard
            if showHistory {
                historyCard
            }
        }
        // Result/history cards fade+rise in instead of popping; this is
        // capsule-local only and touches no settled app animation.
        .animation(.easeOut(duration: 0.25), value: isMatched)
        .animation(.easeOut(duration: 0.22), value: showHistory)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 28)
        // 实测内容高度驱动胶囊高度：背景 GeometryReader 只读
        // VStack 的固有高度（无弹性 spacer，胶囊变高不会反过来
        // 撑大内容，无反馈环）；量化到 4pt 且变化不足 4pt 不回传，
        // 电平律动/状态文案微调不触发胶囊反复 resize。
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { reportContentHeight(proxy.size.height) }
                    .onChange(of: proxy.size.height) { reportContentHeight($0) }
            }
        }
        .onAppear {
            if case .idle = service.phase {
                service.startListening()
            }
        }
        .onDisappear {
            service.stop()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.audio, .movie, .mpeg4Movie, .quickTimeMovie],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                service.recognizeAudioFile(at: url)
            }
        }
        #if os(iOS)
        .onChange(of: pickedVideoItem) { newItem in
            guard let newItem else { return }
            isLoadingPickedVideo = true
            Task { @MainActor in
                defer {
                    isLoadingPickedVideo = false
                    pickedVideoItem = nil
                }
                do {
                    if let imported = try await newItem.loadTransferable(type: PickedMediaTransferable.self) {
                        service.recognizeAudioFile(at: imported.url)
                    } else {
                        ToastCenter.shared.show("无法读取所选录屏/视频，请尝试从「文件」导入")
                    }
                } catch {
                    ToastCenter.shared.show("导入视频失败：\(error.localizedDescription)")
                }
            }
        }
        #endif
    }

    /// 内容高度 + 抓手/标题栏约 68pt = 胶囊目标高度；钳在
    /// 520...900：下限保证聆听态不挤，上限后结果/历史在
    /// 胶囊内滚动（呈现层另有 0.95 屏高钳制，小屏/横屏不溢出）。
    private func reportContentHeight(_ contentHeight: CGFloat) {
        guard contentHeight > 0 else { return }
        let needed = min(max(((contentHeight + 68) / 4).rounded(.up) * 4, 520), 900)
        if abs(needed - sheetHeight) >= 4 {
            sheetHeight = needed
        }
    }

    // MARK: - Stage

    private var isMatched: Bool {
        if case .matched = service.phase { return true }
        return false
    }

    private var isListening: Bool {
        if case .listening = service.phase { return true }
        return false
    }

    private var level: Float {
        if case .listening(_, let level, _) = service.phase { return level }
        return 0
    }

    private var statusText: String {
        switch service.phase {
        case .idle:
            return "点开始识别，聆听周围的音乐"
        case .listening(_, _, let status):
            return status
        case .matched:
            return "识别成功"
        case .notFound(let message), .failed(let message):
            return message
        }
    }

    private var stageCard: some View {
        VStack(spacing: 14) {
            #if os(macOS)
            Picker("识曲音源", selection: Binding(
                get: { service.preferredInputMode },
                set: { newMode in
                    service.preferredInputMode = newMode
                    service.startListening(mode: newMode)
                }
            )) {
                ForEach(SongRecognitionService.InputMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .tint(Theme.accent)
            #endif

            ZStack {
                Circle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    .overlay {
                        Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    }
                    .frame(width: 96, height: 96)
                    .scaleEffect(isListening ? 1 + CGFloat(level) * 0.18 : 1)
                    .animation(.easeOut(duration: 0.18), value: level)
                Image(systemName: stageIcon)
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(isListening ? Theme.accent : Color.primary)
            }
            .padding(.top, 6)

            waveform

            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                if isListening {
                    service.stop()
                } else {
                    service.startListening()
                }
            } label: {
                Text(isListening ? "停止" : "开始识别")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Theme.accent, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isListening ? "停止识曲" : "开始识别")
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background { Color.clear.compatGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous)) }
    }

    private var stageIcon: String {
        switch service.phase {
        case .matched: return "checkmark"
        case .notFound, .failed: return "exclamationmark"
        default: return "mic"
        }
    }

    /// 红色波形：条高随实时电平律动，静止时收成一排小点。
    private var waveform: some View {
        HStack(spacing: 4) {
            ForEach(0..<17, id: \.self) { index in
                let height: CGFloat = barHeight(index: index)
                Capsule()
                    .fill(isListening ? Theme.accent : Color.secondary.opacity(0.4))
                    .frame(width: 3.5, height: max(5, height))
            }
        }
        .frame(height: 38)
        .animation(.easeOut(duration: 0.16), value: level)
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int) -> CGFloat {
        guard isListening else { return 5 }
        let center: Double = 1 - abs(Double(index) - 8) / 9
        let wave: Double = 0.55 + 0.45 * sin(Double(index) * 1.7)
        return 5 + CGFloat(level) * 30 * CGFloat(center) * CGFloat(wave)
    }

    // MARK: - Options

    private var optionsRow: some View {
        HStack(spacing: 12) {
            optionButton(icon: "play.circle", title: "识别当前播放") {
                service.recognizeCurrentPlayingTrack()
            }
            optionButton(icon: "doc.badge.plus", title: "音频文件") {
                showFileImporter = true
            }
            #if os(iOS)
            PhotosPicker(selection: $pickedVideoItem, matching: .videos, photoLibrary: .shared()) {
                optionLabel(icon: "photo.on.rectangle", title: isLoadingPickedVideo ? "导入中…" : "录屏文件")
            }
            .buttonStyle(.pressable)
            #endif
            optionButton(icon: "clock.arrow.circlepath", title: "识曲历史") {
                withAnimation(.easeOut(duration: 0.22)) { showHistory.toggle() }
            }
        }
    }

    private func optionButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            optionLabel(icon: icon, title: title)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
    }

    private func optionLabel(icon: String, title: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .light))
                .foregroundStyle(.primary)
            Text(title)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background { Color.clear.compatGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - Lyric fallback

    private var lyricCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.quote")
                .foregroundStyle(.secondary)
            TextField("听到的歌词片段", text: $lyricPhrase)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit { submitLyric() }
            Button("搜索") { submitLyric() }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .disabled(lyricPhrase.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background { Color.clear.compatGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous)) }
    }

    private func submitLyric() {
        let phrase = lyricPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return }
        service.searchByLyricPhrase(phrase)
    }

    // MARK: - Matched

    private func matchedCard(primary: RecognizedSong, alternates: [RecognizedSong], hits: [PlatformTrackHit]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                coverImage(urlString: primary.coverURL, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(primary.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(primary.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(primary.sourceEngine.rawValue)
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                }
                Spacer(minLength: 0)
            }

            if !alternates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(alternates) { alternate in
                            Button {
                                service.selectAlternateCandidate(
                                    alternate,
                                    allCandidates: [primary] + alternates)
                            } label: {
                                Text("\(alternate.title) · \(alternate.artist)")
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background { Color.clear.compatGlass(in: Capsule()) }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                }
            }

            if service.isSearchingPlatforms {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在四平台搜索可播放版本…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if hits.isEmpty {
                Text("四平台暂未搜到可播放版本，可重试或换备选候选。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(hits) { hit in
                    Button {
                        service.playHit(hit, in: hits)
                    } label: {
                        HStack(spacing: 12) {
                            coverImage(urlString: hit.track.album.picUrl, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.track.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(hit.track.artistNames)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Text(hit.provider.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "play.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.accent)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("播放 \(hit.track.name)，\(hit.provider.name)")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { Color.clear.compatGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous)) }
    }

    private func coverImage(urlString: String?, size: CGFloat) -> some View {
        Group {
            if let url = urlString?.resizedImageURL(160) {
                // Existing image cache: no re-download/re-decode on
                // redraw, thumbnail-sized instead of full cover.
                CachedAsyncImage(url: url, animated: false) {
                    Color.primary.opacity(0.08)
                }
            } else {
                Color.primary.opacity(0.08)
                    .overlay {
                        Image(systemName: "music.note")
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
    }

    // MARK: - History

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("识曲历史")
                    .font(.headline)
                Spacer()
                if !history.items.isEmpty {
                    Button("清空") { history.clearAll() }
                        .font(.footnote)
                        .foregroundStyle(Theme.accent)
                }
            }
            if history.items.isEmpty {
                Text("暂无识曲记录")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(history.items.prefix(10)) { item in
                    HStack(spacing: 12) {
                        coverImage(urlString: item.coverURL, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(item.artist)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Button {
                            service.searchByLyricPhrase(item.searchQuery)
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(Theme.accent)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel("搜索 \(item.title)")
                        Button {
                            history.remove(item.id)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel("删除 \(item.title) 的识曲记录")
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { Color.clear.compatGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous)) }
    }
}

#if os(iOS)
/// PhotosPicker 录屏导入：复制到临时文件后走文件识别。
private struct PickedMediaTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("recognition-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: destination)
            return PickedMediaTransferable(url: destination)
        }
    }
}
#endif
