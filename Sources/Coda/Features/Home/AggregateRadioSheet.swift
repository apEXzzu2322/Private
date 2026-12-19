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
    /// `CardTapDragGuard`), fed passively by the shelf's own pan
    /// on iOS — no SwiftUI drag observer on the card.
    @State private var tapDragGuard = CardTapDragGuard()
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
        // No SwiftUI drag observer on this card: that froze the
        // shelf (see `CardTapDragGuard`). Tap suppression is fed
        // passively by the shelf's own pan; the button, its
        // press-pulse style and the hover/loading play button
        // are untouched, so tap animation is unchanged.
        .modifier(FeaturedTapDragGuardModifier(guardBox: tapDragGuard))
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
        guard !tapDragGuard.suppressesTap() else { return }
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
/// Black-and-white liquid-glass grouped cards, compact density; the red
/// accent is reserved for the primary action and the switches.
struct AggregateRadioConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roaming = AggregateRoamingService.shared
    @ObservedObject private var mode = AggregateMode.shared
    /// Fixed slot for the frequency digit (scaled with Dynamic Type):
    /// the digit itself must never change the row's layout width.
    @ScaledMetric(relativeTo: .caption) private var weightDigitWidth: CGFloat = 18
    private let player = PlayerService.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
                    Text("参与电台的平台与模式")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    if mode.browsingProviders.isEmpty {
                        emptyCard
                    } else {
                        ForEach(mode.browsingProviders, id: \.rawValue) { provider in
                            providerCard(provider)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("聚合电台")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(.primary)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }

    // MARK: - Cards

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                        .frame(height: 40)
                        .background(Theme.accent, in: Capsule())
                        .foregroundStyle(.white)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(roaming.isLoading)
                .opacity(roaming.isLoading ? 0.55 : 1)

                if roaming.isActiveSession {
                    Button {
                        Task { await roaming.appendMore(to: player) }
                    } label: {
                        Label("续播一批", systemImage: "plus.circle")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .compatGlass(interactive: true, in: Capsule())
                            .foregroundStyle(.primary)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(roaming.isLoading)
                    .opacity(roaming.isLoading ? 0.55 : 1)
                }
            }
        }
        .padding(14)
        .compatGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var emptyCard: some View {
        Text("当前没有启用的音乐平台，请先在设置中登录或启用音乐平台。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .compatGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func providerCard(_ provider: MusicProvider) -> some View {
        let selected = roaming.isProviderSelected(provider)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PlatformMark(provider: provider, size: 18)
                    .foregroundStyle(.primary)
                Text(provider.name)
                    .font(.subheadline.weight(.semibold))
                if mode.userID(of: provider) != nil {
                    Text("已登录")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { roaming.isProviderSelected(provider) },
                    set: { roaming.setProvider(provider, selected: $0) }
                ))
                .labelsHidden()
                .tint(Theme.accent)
            }
            .frame(minHeight: 36)

            if selected {
                Divider()
                    .padding(.vertical, 6)
                ForEach(Array(PlatformRoamingMode.laneModes.enumerated()), id: \.element.id) { index, item in
                    laneRow(item, provider: provider)
                    if index < PlatformRoamingMode.laneModes.count - 1 {
                        Divider()
                            .padding(.leading, 12)
                    }
                }
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .compatGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(.easeInOut(duration: 0.22), value: selected)
    }

    private func laneRow(_ item: PlatformRoamingMode, provider: MusicProvider) -> some View {
        let isOn = roaming.isModeSelected(item, for: provider)
        let weight = roaming.laneWeight(item, for: provider)
        return HStack(spacing: 10) {
            Text(item.displayName)
                .font(.subheadline)
                .foregroundStyle(isOn ? .primary : .secondary)
                .lineLimit(1)
            Spacer()
            // Always laid out (faded out when the lane is off) so the
            // frequency group keeps its width and the switch stays in
            // place instead of jumping to the row's trailing edge.
            // Every part of this group has a fixed layout width — the
            // digit sits in a fixed-width slot in a monospaced-digit
            // font and the stepper reserves a fixed frame — so tapping
            // +/- can never widen or narrow the group and shove the
            // stepper or the switch sideways.
            HStack(spacing: 6) {
                Text("频率")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Text("\(weight)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(width: weightDigitWidth, alignment: .center)
                Stepper(
                    "",
                    value: Binding(
                        get: { roaming.laneWeight(item, for: provider) },
                        set: { roaming.setLaneWeight($0, mode: item, for: provider) }
                    ),
                    in: 1...3
                )
                .labelsHidden()
                .fixedSize()
                .frame(width: 94, alignment: .center)
            }
            .opacity(isOn ? 1 : 0)
            .allowsHitTesting(isOn)
            .accessibilityHidden(!isOn)
            // No layout animation when the weight changes: the digit
            // swaps in place and nothing else in the row moves.
            .animation(nil, value: weight)
            Toggle("", isOn: Binding(
                get: { roaming.isModeSelected(item, for: provider) },
                set: { roaming.setMode(item, selected: $0, for: provider) }
            ))
            .labelsHidden()
            .fixedSize()
            .tint(Theme.accent)
        }
        .frame(minHeight: 40)
        .padding(.leading, 12)
        .animation(.easeInOut(duration: 0.2), value: isOn)
    }
}
