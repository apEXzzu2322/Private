import SwiftUI

/// One signed-in platform's account as the library header shows it.
struct LibraryAccountEntry: Identifiable, Equatable {
    let provider: MusicProvider
    let nickname: String
    let avatarURL: String?
    var id: MusicProvider { provider }
}

extension LibraryAccountEntry {
    /// Every signed-in, enabled account, in the user's platform order.
    @MainActor static var enabled: [LibraryAccountEntry] {
        let mode = AggregateMode.shared, account = AccountStore.shared
        return mode.providers.compactMap { provider in
            // The saved account leads for every platform, base included:
            // reading the base from the live profile instead changed the
            // entry's nickname/avatar URL mid-cycle (the profile clears and
            // reloads on a base switch), restarting the avatar spring and
            // flashing the placeholder. The saved copy is kept in step with
            // the profile, so the entry now only moves, never changes.
            if let item = mode.account(of: provider)
                ?? MusicAccountManager.shared.accounts.first(where: {
                    $0.provider == provider && $0.userID == MusicAccountManager.shared.liveUserID(of: provider)
                }) {
                return LibraryAccountEntry(provider: provider, nickname: item.nickname, avatarURL: item.avatarURL)
            }
            if provider == account.provider, let profile = account.profile {
                return LibraryAccountEntry(provider: provider, nickname: profile.nickname, avatarURL: profile.avatarUrl)
            }
            return nil
        }
    }
}

/// A shortcut beyond cloud, recents and downloads: a labeled capsule where the
/// header has room, else an item of its "more" menu.
struct LibraryShortcut: Identifiable {
    let title: String
    let icon: String
    var isDisabled: Bool = false
    let action: () -> Void
    var id: String { icon }
}

/// Every signed-in platform at the top of the library at once: the avatars on
/// the left, the platforms' marks and the first account's name on the right,
/// then the shortcuts. Swiping the avatars cycles the platform order (see
/// `cyclePlatforms(next:)`); the accounts themselves are not tapped.
struct LibraryAccountHeader: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let hasCollections: Bool
    let onLogin: () -> Void
    let onRecents: () -> Void
    let onDownloads: () -> Void
    let onCollections: () -> Void
    /// Shortcuts that sit behind "more" where the row is narrow.
    let extras: [LibraryShortcut]

    @State private var width: CGFloat = 0
    @State private var shortcutsWidth: CGFloat = 0
    /// The labeled rows' natural widths, read off `shortcutRulers`.
    @State private var fullRowWidth: CGFloat = .infinity
    @State private var mainRowWidth: CGFloat = .infinity
    @State private var adoptTask: Task<Void, Never>?

    /// The avatar's side, which is also the right column's height: the platform
    /// line sits on the avatar's top edge and the shortcuts on its bottom edge.
    static var height: CGFloat { 100 }
    /// From this width on, every account's avatar is laid out side by side.
    private static let wideWidth: CGFloat = 600

    private var isWide: Bool { width >= Self.wideWidth }

    /// The one spring a platform cycle moves with: avatars, name, marks and
    /// the by-platform shelves (`AggregateLibrarySections`) share it, so the
    /// whole page settles together instead of in pieces. It is keyed on the
    /// provider order alone, never the whole entries: becoming the base
    /// platform refreshes that account's profile, and Qishui's signed avatar
    /// URL (and sometimes nickname) changes with every refresh, which used
    /// to restart the spring mid-cycle and ghost the front avatar.
    static let cycleSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)

    /// Cycles the signed-in, enabled platforms through the user's order,
    /// wrapping around: a left swipe brings the next platform to the front,
    /// a right swipe the last one. The rotated platforms lead the saved
    /// order — so the front avatar, the first platform in settings and the
    /// first platform shelf always agree — and every other platform keeps
    /// its relative place behind them. The default request context then
    /// follows the new first platform, as it does after a settings drag.
    private func cyclePlatforms(next: Bool) {
        let mode = AggregateMode.shared
        let cycle = mode.providers
        guard cycle.count > 1 else { return }
        let rotated = next ? Array(cycle.dropFirst()) + [cycle[0]]
                           : [cycle[cycle.count - 1]] + Array(cycle.dropLast())
        // Rotate only the signed-in, enabled platforms within the slots they
        // already occupy: guest, disabled and signed-out platforms keep their
        // exact places instead of being permanently demoted behind the cycle.
        var queue = rotated[...]
        let order = mode.order.map { cycle.contains($0) ? queue.removeFirst() : $0 }
        withAnimation(Self.cycleSpring) { mode.setOrder(order) }
        // Coalesce bursts: one waiter adopting the final front platform,
        // not one 60-second retry loop per swipe.
        adoptTask?.cancel()
        adoptTask = Task { await adoptBaseUntilSettled() }
    }

    /// `adoptBase` stands down while another switch is in flight, and a base
    /// switch lasts as long as its bootstrap (network included), so a burst
    /// of swipes used to strand the default context on an intermediate
    /// platform once a short retry budget ran out. Wait out any switch in
    /// flight, then adopt whatever the order's front is by then; give up
    /// only when no switch is running and adoption plainly cannot move.
    private func adoptBaseUntilSettled() async {
        for _ in 0..<120 {
            if Task.isCancelled { return }
            if AggregateMode.shared.providers.first == AccountStore.shared.provider { return }
            if MusicAccountManager.shared.isSwitching {
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let adopted = await AggregateMode.shared.adoptBase()
            if AggregateMode.shared.providers.first == AccountStore.shared.provider { return }
            if !adopted && !MusicAccountManager.shared.isSwitching { return }
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.component) {
            LibraryAvatarStack(entries: entries, side: Self.height, fansOut: isWide,
                               onCycle: cyclePlatforms)
            VStack(alignment: .leading, spacing: 0) {
                platformLine
                    .animation(Self.cycleSpring, value: entries.map(\.provider))
                Spacer(minLength: 2)
                nameLine
                    .animation(Self.cycleSpring, value: entries.map(\.provider))
                Spacer(minLength: 2)
                shortcuts
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: Self.height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ViewBuilder
    private var platformLine: some View {
        Group {
            if entries.count > 1 {
                HStack(spacing: 6) {
                    ForEach(entries) { PlatformMark(provider: $0.provider, size: 16) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(entries.map(\.provider.name).joined(separator: "、"))
            } else if let provider = entries.first?.provider {
                HStack(spacing: 6) {
                    PlatformMark(provider: provider, size: 16)
                    Text(provider.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 6) {
                    AppIconImage(cornerRadius: 4)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: "Coda")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(height: 16)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var nameLine: some View {
        if let first = entries.first {
            Text(first.nickname)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.tail)
                // A new front account crossfades in with the avatar cycle.
                .id(first.provider)
                .transition(.opacity)
        } else {
            Button(action: onLogin) {
                Text("登录 Coda")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .buttonStyle(.plain)
        }
    }

    /// The widest row that fits: every shortcut labeled, then the three main ones
    /// labeled with the rest behind "more", then four equally spaced circles.
    ///
    /// Not a `ViewThatFits`: it rebuilds its candidates on every measurement, and
    /// on iOS 18 a `Menu` among them invalidates the layout each time it is
    /// rebuilt. The library tab stays mounted, so that loop held the main thread
    /// at 100% CPU on every page from launch on. Static labels are measured
    /// instead, and only the row on screen is ever built.
    private var shortcuts: some View {
        Group {
            if fullRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: true)
            } else if mainRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: false)
            } else {
                circleRow
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        // `minWidth: 0` keeps a wide row from stretching the width it is chosen by.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shortcutsWidth = $0 }
        .background { shortcutRulers }
    }

    private var shortcutRulers: some View {
        ZStack {
            labeledRowRuler(includingExtras: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullRowWidth = $0 }
            labeledRowRuler(includingExtras: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { mainRowWidth = $0 }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// `labeledRow`'s size without its buttons, menu and glass.
    private func labeledRowRuler(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            LibraryShortcutCapsuleLabel(title: String(localized: "云盘"), icon: "icloud")
            LibraryShortcutCapsuleLabel(title: String(localized: "最近"), icon: "clock")
            LibraryShortcutCapsuleLabel(title: String(localized: "下载"), icon: "arrow.down")
            if includingExtras {
                ForEach(extras) { LibraryShortcutCapsuleLabel(title: $0.title, icon: $0.icon) }
            } else if !extras.isEmpty {
                Color.clear.frame(width: LibraryShortcutCapsule.height, height: LibraryShortcutCapsule.height)
            }
        }
        .fixedSize()
    }

    private static let labeledRowSpacing: CGFloat = 8

    // 历史/下载/收藏 carry the settings button's own touch response:
    // interactive glass with a plain style, so the glass swells and springs
    // back exactly as the toolbar gear does. The extras keep static glass
    // with a press scale.
    private func labeledRow(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            Button(action: onRecents) {
                LibraryShortcutCapsule(title: String(localized: "历史"), icon: "clock", interactive: true)
            }
            .buttonStyle(.plain)
            Button(action: onDownloads) {
                LibraryShortcutCapsule(title: String(localized: "下载"), icon: "arrow.down", interactive: true)
            }
            .buttonStyle(.plain)
            collectionsButton { LibraryShortcutCapsule(title: String(localized: "收藏"), icon: "star", interactive: true) }
            if includingExtras {
                ForEach(extras) { extra in
                    Button(action: extra.action) { LibraryShortcutCapsule(title: extra.title, icon: extra.icon) }
                        .buttonStyle(.pressable)
                        .disabled(extra.isDisabled)
                        .opacity(extra.isDisabled ? 0.4 : 1)
                }
            } else if !extras.isEmpty {
                moreMenu(side: LibraryShortcutCapsule.height)
            }
        }
        .fixedSize()
    }

    private var circleRow: some View {
        // Equal gaps between the circles, so the row fills the column's width.
        HStack(spacing: 0) {
            Button(action: onRecents) { LibraryShortcutCircle(icon: "clock", interactive: true) }
                .buttonStyle(.plain)
                .accessibilityLabel("历史")
            Spacer(minLength: 8)
            Button(action: onDownloads) { LibraryShortcutCircle(icon: "arrow.down", interactive: true) }
                .buttonStyle(.plain)
                .accessibilityLabel("下载")
            Spacer(minLength: 8)
            collectionsButton { LibraryShortcutCircle(icon: "star", interactive: true) }
            if !extras.isEmpty {
                Spacer(minLength: 8)
                moreMenu(side: 48)
            }
        }
    }

    private func collectionsButton(@ViewBuilder label: () -> some View) -> some View {
        Button(action: onCollections, label: label)
            .buttonStyle(.plain)
            .disabled(!hasCollections)
            .opacity(hasCollections ? 1 : 0.4)
            .accessibilityLabel("收藏")
            .accessibilityIdentifier("profileCollections")
    }

    private func moreMenu(side: CGFloat) -> some View {
        Menu {
            ForEach(extras) { extra in
                Button(action: extra.action) { Label(extra.title, systemImage: extra.icon) }
                    .disabled(extra.isDisabled)
            }
        } label: {
            LibraryShortcutCircle(icon: "ellipsis", interactive: true, side: side)
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .accessibilityLabel("更多操作")
    }
}

/// One round icon-only shortcut.
private struct LibraryShortcutCircle: View {
    let icon: String
    /// The glass's own touch response, as on the settings button.
    var interactive = false
    var side: CGFloat = 48

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: side * 20 / 48, weight: .semibold))
            .frame(width: side, height: side)
            .libraryGlass(in: Circle(), interactive: interactive)
    }
}

/// One shortcut as an icon and its name in a capsule, for wide headers.
private struct LibraryShortcutCapsule: View {
    static let height: CGFloat = 44
    let title: String
    let icon: String
    /// The glass's own touch response, as on the settings button.
    var interactive = false

    var body: some View {
        LibraryShortcutCapsuleLabel(title: title, icon: icon)
            .libraryGlass(in: Capsule(), interactive: interactive)
    }
}

/// The capsule's content at its full size, without the glass.
private struct LibraryShortcutCapsuleLabel: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: LibraryShortcutCapsule.height)
    }
}

extension View {
    /// The one surface every button of the library page sits on. On iOS before 26
    /// the glass does not take taps, so the shape does (see AGENTS.md).
    func libraryGlass(in shape: some Shape, interactive: Bool = false) -> some View {
        #if os(macOS)
        // The three shortcut buttons rely on the glass's own press response
        // (plain style, as on iOS); dropping `interactive` here left macOS
        // with no press feedback at all.
        compatGlass(interactive: interactive, in: shape)
            .contentShape(Rectangle())
        #else
        compatGlass(interactive: interactive, in: shape)
            .contentShape(shape)
        #endif
    }
}

/// Every signed-in account's avatar, the first one in front. Wide, they all sit
/// side by side; narrow, at most two peek out from behind the first. A swipe
/// cycles the platform order (`onCycle(true)` for the next platform, `false`
/// for the last); taps do nothing.
private struct LibraryAvatarStack: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let side: CGFloat
    let fansOut: Bool
    let onCycle: (Bool) -> Void

    @State private var dragOffset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var step: CGFloat { fansOut ? side * 0.4 : 14 }
    private var shownBehind: Int { min(max(entries.count - 1, 0), fansOut ? entries.count : 2) }

    var body: some View {
        let behind = shownBehind
        ZStack(alignment: .leading) {
            if entries.isEmpty {
                placeholder
                    .frame(width: side, height: side)
                    .clipShape(Circle())
            }
            // Every avatar stays mounted, keyed by platform: rendering only
            // the visible prefix inserted/removed the tail avatar on each
            // cycle, which flickered at the back of the stack. Avatars past
            // the visible depth sit at the tail slot, fully transparent,
            // and slide/fade through it as the order rotates.
            ForEach(Array(entries.enumerated()), id: \.element.id) { depth, entry in
                let shown = min(depth, behind)
                avatar(entry)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.background, lineWidth: shown == 0 ? 0 : 2))
                    .scaleEffect(fansOut ? 1 : 1 - CGFloat(shown) * 0.12, anchor: .trailing)
                    .offset(x: CGFloat(shown) * step)
                    .opacity(fansOut || depth == 0 ? 1
                             : depth > behind ? 0 : 0.75 - Double(depth) * 0.15)
                    .zIndex(Double(entries.count - depth))
            }
        }
        .frame(width: side + CGFloat(behind) * step, height: side, alignment: .leading)
        .offset(x: dragOffset)
        .contentShape(Rectangle())
        // Simultaneous, so a vertical scroll starting on the avatars still
        // scrolls; only a mostly-horizontal swipe cycles the platforms.
        .simultaneousGesture(swipe, including: entries.count > 1 ? .all : .none)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: fansOut)
        .animation(reduceMotion ? nil : LibraryAccountHeader.cycleSpring, value: entries.map(\.provider))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entries.isEmpty ? String(localized: "未登录") : entries.map(\.nickname).joined(separator: "、"))
        .accessibilityHint(entries.count > 1 ? "左右滑动切换平台顺序" : "")
        .accessibilityAction(named: "下一个平台") { onCycle(true) }
        .accessibilityAction(named: "上一个平台") { onCycle(false) }
    }

    /// Left brings the next platform to the front, right the last one,
    /// wrapping around. The stack leans with the finger and springs back as
    /// the new front avatar settles in, on the shared cycle spring.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                let dx = value.translation.width, dy = value.translation.height
                // Clearly horizontal only: a diagonal scroll must not lean
                // the stack, let alone cycle it.
                dragOffset = abs(dx) >= abs(dy) * 1.4 ? min(max(dx * 0.35, -34), 34) : 0
            }
            .onEnded { value in
                let dx = value.translation.width, dy = value.translation.height
                let flick = value.predictedEndTranslation.width
                // The flick must agree with the drag: a reverse flick is
                // the user throwing the swipe back to cancel it, and a
                // diagonal flick must not cycle against its direction.
                let flickAgrees = flick * dx > 0
                let flickCancels = flick * dx < 0 && abs(flick) >= 110
                let commit = abs(dx) >= abs(dy) * 1.4 && !flickCancels
                    && (abs(dx) >= 44 || (abs(dx) >= 18 && flickAgrees && abs(flick) >= 110))
                withAnimation(reduceMotion ? nil : LibraryAccountHeader.cycleSpring) { dragOffset = 0 }
                if commit { onCycle(dx < 0) }
            }
    }

    private func avatar(_ entry: Entry) -> some View {
        LibraryAvatarImage(url: entry.avatarURL.flatMap(URL.init(string:)), side: side)
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "person.fill")
                .font(.system(size: side * 0.4))
                .foregroundStyle(.secondary)
        }
    }
}

/// One account avatar in the stack. Unlike `CachedAsyncImage`, a URL change
/// for the same signed ByteDance resource (Qishui re-issues its avatar URL
/// with a fresh signature on every profile refresh, which a base switch
/// triggers) keeps the pixels already on screen instead of dropping to the
/// placeholder and crossfading back over a slow CDN — that flash, landing
/// mid-cycle, was the front avatar's flicker/ghosting. The resource is its
/// path; the signature lives in the query. Any other URL change
/// (another account, a genuinely new avatar) loads as before, placeholder
/// first, so a stale face is never shown for someone else.
private struct LibraryAvatarImage: View {
    let url: URL?
    let side: CGFloat
    /// The signed resource `url` names, when it is one (see below).
    private let resourceKey: String?

    private struct Shown {
        let url: URL
        let image: PlatformImage
        let resourceKey: String?
    }

    @State private var shown: Shown?
    /// The URL the running load belongs to, so a preview or result from a
    /// superseded load cannot replace a newer avatar.
    @State private var requestedURL: URL?

    init(url: URL?, side: CGFloat) {
        self.url = url
        self.side = side
        let key = url.flatMap(Self.signedResourceKey)
        resourceKey = key
        // Seed from the in-memory cache, as `CachedAsyncImage` does, so a
        // re-created stack shows the avatar at once instead of flashing.
        _shown = State(initialValue: url.flatMap { seeded in
            ImageCache.shared.cachedImage(for: seeded).map {
                Shown(url: seeded, image: $0, resourceKey: key)
            }
        })
    }

    var body: some View {
        ZStack {
            if let image = displayedImage {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "person.fill")
                        .font(.system(size: side * 0.4))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: url) { await load() }
    }

    private var displayedImage: PlatformImage? {
        guard let url else { return nil }
        if let shown, shown.url == url || (resourceKey != nil && shown.resourceKey == resourceKey) {
            return shown.image
        }
        return ImageCache.shared.cachedImage(for: url)
    }

    private func load() async {
        guard let url else { requestedURL = nil; return }
        requestedURL = url
        if let shown {
            if shown.url == url { return }
            if resourceKey != nil, shown.resourceKey == resourceKey {
                // Same pixels under a fresh signature: adopt the new URL
                // and keep showing them, with no reload at all.
                self.shown = Shown(url: url, image: shown.image, resourceKey: resourceKey)
                return
            }
        }
        if let memory = ImageCache.shared.cachedImage(for: url) {
            shown = Shown(url: url, image: memory, resourceKey: resourceKey)
            return
        }
        let loaded = await ImageCache.shared.image(for: url) { preview in
            // A cached variant may stand in while the real one loads, but
            // never over an avatar already on screen for this URL, and
            // never from a load a newer URL has superseded.
            guard requestedURL == url, displayedImage == nil else { return }
            shown = Shown(url: url, image: preview, resourceKey: resourceKey)
        }
        guard !Task.isCancelled, requestedURL == url, let loaded else { return }
        shown = Shown(url: url, image: loaded, resourceKey: resourceKey)
    }

    /// The resource a signed ByteDance URL names: its path, ignoring the
    /// CDN shard host and the query/fragment that carry the signature, with
    /// size segments (`100x100`, `720x720`) collapsed — the same avatar is
    /// issued at either. Restricted to those hosts: elsewhere a query can
    /// identify the image itself, and treating it as a signature would
    /// pin a stale face.
    private static func signedResourceKey(_ url: URL) -> String? {
        guard let host = url.host?.lowercased(), String.isByteDanceImageHost(host),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.count > 1 else { return nil }
        return path.split(separator: "/", omittingEmptySubsequences: false).map { segment in
            let size = segment.split(separator: "x", omittingEmptySubsequences: false)
            let isSize = size.count == 2 && size.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
            return isSize ? "*" : String(segment)
        }.joined(separator: "/")
    }
}
