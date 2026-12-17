// SPDX-License-Identifier: AGPL-3.0-only
// Ported from 91vrvd/Coda (AGPL-3.0) AggregateRoamingSheet, adapted: the
// card sits in the recommendation page's featured （每日推荐大卡） row in the
// daily card's own UI, wears the aggregate liked playlist's cover, and is
// named 「聚合电台」 to stay distinct from the library's 「聚合漫游」 group.
import SwiftUI

/// The aggregate radio as a featured-row card, drawn exactly like a daily
/// recommendation card. Tapping starts the radio; long-press configures it.
/// It is not a theme section: section reorder/hide never applies to it, and
/// the daily cards beside it are untouched.
struct AggregateRadioCard: View {
    /// The aggregate 「我喜欢的音乐」 cover, scoped to the current accounts.
    let coverURL: URL?
    /// Fallback palette / play-button tint: the first participating platform.
    private var provider: MusicProvider { roaming.selectedProviders.first ?? .netease }
    private var detail: String { roaming.activeSourcesSummary }

    @ObservedObject private var roaming = AggregateRoamingService.shared
    @State private var isHovering = false
    @State private var hoverExit: Task<Void, Never>?
    @State private var showsConfig = false
    /// Same featured-row tap suppression as the daily cards (see
    /// `CardTapDragGuard`): this card had no drag observer at all,
    /// so a shelf swipe starting on it could only end as its tap.
    @State private var tapDragGuard = CardTapDragGuard()
    /// True for the whole drag touch, however long the finger
    /// rests on the card before releasing (see `CardTapDragGuard`).
    @GestureState private var isDragActive = false
    private let player = PlayerService.shared

    var body: some View {
        Button(action: tapStart) {
            FeaturedCard(provider: provider, coverURL: coverURL,
                         headline: String(localized: "聚合电台"),
                         caption: roaming.isActiveSession
                             ? String(localized: "电台播放中") : String(localized: "跨平台推荐"),
                         detail: detail, hidesMark: isHovering,
                         markIcon: "dot.radiowaves.left.and.right")
                #if os(macOS)
                .overlay(alignment: .topTrailing) { playButton }
                #endif
        }
        .buttonStyle(InteractiveCardStyle(showShadow: false))
        #if os(iOS)
        .overlay(alignment: .topTrailing) { playButton }
        #endif
        .scrollAwareHover(perform: hover)
        .onDisappear {
            hoverExit?.cancel()
            isHovering = false
        }
        .contextMenu {
            Button("播放聚合电台", systemImage: "play.fill", action: start)
            if roaming.isActiveSession {
                Button("续播一批", systemImage: "plus.circle") {
                    Task { await roaming.appendMore(to: player) }
                }
            }
            Button("配置聚合电台…", systemImage: "slider.horizontal.3") { showsConfig = true }
        }
        // Simultaneous, so the button, the context menu and the
        // row's scrolling all keep their gestures; this only
        // observes drag movement for tap suppression.
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .updating($isDragActive) { _, active, _ in active = true }
                .onChanged { _ in tapDragGuard.noteDrag() }
                .onEnded { _ in tapDragGuard.noteDrag() }
        )
        .accessibilityLabel("聚合电台，\(detail)")
        .accessibilityAction(named: "播放聚合电台", start)
        .sheet(isPresented: $showsConfig) {
            AggregateRadioConfigSheet()
        }
    }

    @ViewBuilder
    private var playButton: some View {
        ZStack {
            if roaming.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 36, height: 36)
                    .background(.white, in: Circle())
                    .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                    .padding(9)
                    .transition(.opacity)
            } else if isHovering {
                FeaturedCardPlayButton(provider: provider, visible: true, action: start)
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .animation(AppAnimation.spring, value: isHovering)
        .animation(AppAnimation.spring, value: roaming.isLoading)
    }

    /// The card's own tap: suppressed right after a drag on the
    /// card, so a shelf swipe never starts the radio. Context-menu
    /// and play-button actions call `start()` directly.
    private func tapStart() {
        guard !tapDragGuard.suppressesTap(dragActive: isDragActive) else { return }
        start()
    }

    private func start() {
        Task { await roaming.startRoaming(in: player) }
    }

    private func hover(_ hovering: Bool) {
        hoverExit?.cancel()
        #if os(iOS)
        // Same as the daily card: Pencil hover ends as the tip touches
        // down; the play button must outlive that tap.
        if !hovering {
            hoverExit = Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !Task.isCancelled { isHovering = false }
            }
            return
        }
        #endif
        isHovering = hovering
    }
}

/// Configuration sheet for the aggregate radio (「聚合电台」).
struct AggregateRadioConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roaming = AggregateRoamingService.shared
    @ObservedObject private var mode = AggregateMode.shared
    private let player = PlayerService.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("把所有已启用音乐平台的私人 FM、每日推荐与猜你喜欢自动去重混合，一键开启全平台随机电台。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                Task {
                                    await roaming.startRoaming(in: player)
                                    dismiss()
                                }
                            } label: {
                                Label(roaming.isLoading ? "正在混合曲库…" : "立即开始聚合电台", systemImage: "play.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            .disabled(roaming.isLoading)

                            if roaming.isActiveSession {
                                Button {
                                    Task { await roaming.appendMore(to: player) }
                                } label: {
                                    Label("续播一批", systemImage: "plus.circle")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                                .disabled(roaming.isLoading)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 4)
                }

                Section("参与电台的平台与模式") {
                    if mode.browsingProviders.isEmpty {
                        Text("当前没有启用的音乐平台，请先在设置中登录或启用音乐平台。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(mode.browsingProviders, id: \.rawValue) { provider in
                            VStack(alignment: .leading, spacing: 8) {
                                Toggle(isOn: Binding(
                                    get: { roaming.isProviderSelected(provider) },
                                    set: { roaming.setProvider(provider, selected: $0) }
                                )) {
                                    HStack(spacing: 8) {
                                        Text(provider.name)
                                            .font(.subheadline.weight(.semibold))
                                        if mode.userID(of: provider) != nil {
                                            Text("已登录")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        }
                                    }
                                }
                                .tint(Theme.accent)

                                if roaming.isProviderSelected(provider) {
                                    Picker("推荐来源", selection: Binding(
                                        get: { roaming.roamingMode(for: provider) },
                                        set: { roaming.setRoamingMode($0, for: provider) }
                                    )) {
                                        ForEach(PlatformRoamingMode.allCases) { item in
                                            Text(item.displayName).tag(item)
                                        }
                                    }
                                    .font(.caption)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("聚合电台")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }
}
