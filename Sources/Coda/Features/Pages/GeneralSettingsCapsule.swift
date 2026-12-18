// SPDX-License-Identifier: AGPL-3.0-only
// 「通用」页胶囊精简：主题保持原 Picker 行，播放/音效/AI 分轨/封面四个入口行，
// 点开后全部进底部胶囊大卡（背景是原界面的毛玻璃、不变暗，深浅色随系统
// material 自适应）。呈现层从原「高级调节大卡」泛化而来，macOS 外观页的
// 高级调节也走同一呈现层，原表单与功能不动。AI 分轨已接完整管线
// （开关 + 人声/伴奏滑杆 + 导出混音/分轨，见 Core/Stems）；分离引擎
// 未注入的构建里明确显示不可用，不假装可用。
import SwiftUI

// MARK: - 通用页胶囊入口

enum GeneralCapsuleKind: Hashable {
    case sound
    case autoMix
    case aiStems

    var title: LocalizedStringKey {
        switch self {
        case .sound: return "音效"
        case .autoMix: return "歌曲过渡"
        case .aiStems: return "分轨"
        }
    }

    var systemImage: String {
        switch self {
        case .sound: return "slider.horizontal.3"
        case .autoMix: return "point.topleft.down.to.point.bottomright.curvepath"
        case .aiStems: return "waveform"
        }
    }

    /// 胶囊高度占页面比例：音效内容最长占大半，其余按内容收，
    /// 大字号/横屏时内容在胶囊内部滚动，不裁切功能。
    var heightFraction: CGFloat {
        switch self {
        // 音效收起高级调节时按此比例，高级展开时页面层升到 0.88，
        // 胶囊随展开/收缩弹性长高/变矮，不留大片空玻璃。
        case .sound: return 0.46
        case .autoMix: return 0.78
        case .aiStems: return 0.78
        }
    }

    var minHeight: CGFloat {
        switch self {
        case .sound: return 320
        case .autoMix: return 520
        case .aiStems: return 520
        }
    }

    var accessibilityID: String {
        switch self {
        case .sound: return "generalCapsuleSound"
        case .autoMix: return "generalCapsuleAutoMix"
        case .aiStems: return "generalCapsuleAIStems"
        }
    }

    var entryAccessibilityID: String {
        switch self {
        case .sound: return "generalEntrySound"
        case .autoMix: return "generalEntryAutoMix"
        case .aiStems: return "generalEntryAIStems"
        }
    }
}

extension View {
    /// 胶囊内容统一内边距，与原高级调节大卡一致。
    func capsuleContentPadding() -> some View {
        padding(.horizontal, Theme.Spacing.phonePage)
            .padding(.top, Theme.Spacing.component)
            .padding(.bottom, Theme.Spacing.group)
    }
}

/// 选项行：标题左、系统 Picker（menu 样式，值 + 红色上下箭头）右。
/// 胶囊层与 Picker 本身都显式带原版红色 tint，修复「关闭/宽广声场」
/// 等选中值在胶囊里变黑；字体保持系统原值。
struct GeneralCapsulePickerRow<Selection: Hashable, Content: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: Selection
    @ViewBuilder var content: () -> Content

    init(_ title: LocalizedStringKey, selection: Binding<Selection>,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        _selection = selection
        self.content = content
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            Text(title)
                .layoutPriority(1)
            Spacer(minLength: Theme.Spacing.control)
            Picker(title, selection: $selection, content: content)
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(Theme.accent)
                .accessibilityLabel(Text(title))
        }
        .frame(minHeight: 36)
    }
}


/// 胶囊是否打开，上报到设置 sheet 根部：打开期间禁用 sheet 下滑关闭，
/// 胶囊下滑只收胶囊、不带走整个设置（SwiftUI DragGesture 拦不住
/// UIKit sheet 的下滑手势，只能临时禁用）。
struct GeneralCapsulePresentedPreferenceKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

// MARK: - 底部胶囊大卡呈现（毛玻璃背景不变暗、抓手区下滑关闭）

/// 把胶囊大卡挂到页面一级：背景是原界面的毛玻璃（不变暗），大卡从底部
/// 带轻微弹性升起、关闭反向下滑。下滑关闭只认抓手 + 标题区，内容滚动/
/// 滑杆/拉杆不误触；过阈值或快甩关闭，没过弹回。原生 sheet 做不到不变暗
/// + 左右小边距的浮卡，所以用页面级浮层；尺寸全部按页面实际大小算，
/// 小屏/横屏/iPad/Mac 都不裁切、不溢出，内容内部滚动。
/// iOS 16.0 起可用（不用 16.4 的 presentationBackground 等新 API）。
struct BottomCapsulePresentation<Item: Hashable, CardContent: View>: ViewModifier {
    @Binding var item: Item?
    private let title: (Item) -> LocalizedStringKey
    private let heightFraction: (Item) -> CGFloat
    private let minHeight: (Item) -> CGFloat
    private let accessibilityID: (Item) -> String
    private let cardContent: (Item) -> CardContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// 下滑关闭时大卡跟手的位移（只向下，上拉带橡皮筋阻尼）。
    @State private var dragOffset: CGFloat = 0
    /// 打开动画期间背景点按不生效：连点入口的第二下落在背景上时
    /// 不能把刚打开的胶囊误关，动画结束才武装背景关闭。
    @State private var backdropArmed = false

    init(item: Binding<Item?>,
         title: @escaping (Item) -> LocalizedStringKey,
         heightFraction: @escaping (Item) -> CGFloat = { _ in 0.88 },
         minHeight: @escaping (Item) -> CGFloat = { _ in 300 },
         accessibilityID: @escaping (Item) -> String = { _ in "bottomCapsule" },
         @ViewBuilder cardContent: @escaping (Item) -> CardContent) {
        _item = item
        self.title = title
        self.heightFraction = heightFraction
        self.minHeight = minHeight
        self.accessibilityID = accessibilityID
        self.cardContent = cardContent
    }

    /// 升起/收起共用同一条轻微弹性曲线，关闭即反向下滑；
    /// Reduce Motion 时降级为短淡入淡出，功能不变。
    private var cardAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2)
                     : .spring(response: 0.45, dampingFraction: 0.84)
    }

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { proxy in
                ZStack(alignment: .bottom) {
                    if let item {
                        backdrop(item)
                            .transition(.opacity)
                        card(item, in: proxy)
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .animation(cardAnimation, value: item)
            // 关闭时浮层是空的，绝不能挡住页面本身的触摸；关闭动画
            // 期间也不再接收点按，避免重复关闭。
            .allowsHitTesting(item != nil)
            .onChange(of: item) { newItem in
                // 关闭动画中途又打开（或直接换一个胶囊）时，把残留的
                // 下滑位移弹回原位，大卡不能停在半路。
                if newItem != nil && dragOffset != 0 {
                    withAnimation(cardAnimation) { dragOffset = 0 }
                }
            }
            .task(id: item) {
                guard item != nil else {
                    backdropArmed = false
                    return
                }
                backdropArmed = false
                try? await Task.sleep(nanoseconds: 300_000_000)
                if !Task.isCancelled { backdropArmed = true }
            }
        }
    }

    /// 原界面的毛玻璃：只模糊、不变暗，深浅色随系统 material 自适应。
    /// 点背景关闭。下滑大卡时背景随之变淡，松手关闭则继续淡出。
    private func backdrop(_ item: Item) -> some View {
        Button {
            // 打开动画期间吞掉点按但不关闭，防连点入口误关；
            // 不用 .disabled，禁用态会把毛玻璃背景一起变淡。
            if backdropArmed { dismiss() }
        } label: {
            backdropFill
                .opacity(1 - Double(min(max(dragOffset, 0) / 500, 0.5)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("关闭") + Text(title(item)))
        .accessibilityIdentifier(accessibilityID(item) + "Backdrop")
    }

    @ViewBuilder
    private var backdropFill: some View {
        if reduceTransparency {
            Rectangle().fill(Platform.windowBackgroundColor)
        } else {
            Rectangle().fill(.thinMaterial)
        }
    }

    private func card(_ item: Item, in proxy: GeometryProxy) -> some View {
        // 左右只留 12pt 小边距；大屏封顶宽度居中，拉杆不被拉得过散。
        let width = min(max(proxy.size.width - 24, 0), 620)
        // 底部浮起小边距；若页面底部还有播放栏等 chrome 占着安全区，
        // 再往上让开，避免大卡被 chrome 压住。
        let bottomMargin = 12 + max(0, proxy.safeAreaInsets.bottom - 34)
        // 高度按入口内容比例占页面，顶部留一截毛玻璃背景可点按关闭；
        // 横屏/小屏按可用高度钳制，内容内部滚动，不裁切。底部让开
        // chrome 后高度还要再钳一层，否则横屏小高时卡顶会溢出页面、
        // 抓手被裁。旋转后按新尺寸重算，残留下滑位移也钳在卡内。
        let available = max(proxy.size.height - bottomMargin - 24, 0)
        let desired = proxy.size.height * heightFraction(item)
        let height = min(max(desired, min(minHeight(item), available)), 780, available)
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        return VStack(spacing: 0) {
            cardHeader(item)
            Divider()
                .padding(.horizontal, Theme.Spacing.phonePage)
            ScrollView {
                cardContent(item)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: width, height: height)
        // 卡内透明缝隙的点按也归卡片，不穿透到背景误关闭。
        .contentShape(shape)
        .clipShape(shape)
        .compatGlass(in: shape)
        .shadow(color: .black.opacity(0.18), radius: 28, y: 10)
        .padding(.bottom, bottomMargin)
        .offset(y: min(dragOffset, max(height - 80, 0)))
        .animation(cardAnimation, value: height)
        // 胶囊层显式带上原版红色，保证 Picker 上下箭头、开关与滑杆
        // 填充与通用页原行一致（各 Picker 另有显式 tint 兜底）。
        .tint(Theme.accent)
        .id(item)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier(accessibilityID(item) + "Card")
        .accessibilityAction(.escape) { dismiss() }
        .onDisappear {
            // 关闭动画走完后清掉下滑位移，下次打开从原位升起。
            // 滑杆/拉杆的草稿提交在各自的 onDisappear 里，不受影响。
            dragOffset = 0
        }
    }

    /// 卡片顶部：抓手 + 标题 + 关闭按钮，整条可下滑拖动关闭。
    /// 拖动区在滚动区之外，不和内部滚动、滑杆、拉杆抢手势。
    private func cardHeader(_ item: Item) -> some View {
        VStack(spacing: Theme.Spacing.small) {
            Capsule()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 36, height: 5)
                .accessibilityHidden(true)
            HStack {
                Text(title(item))
                    .font(Theme.Typography.cardTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .compatGlass(interactive: true, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier(accessibilityID(item) + "Close")
            }
        }
        .padding(.horizontal, Theme.Spacing.phonePage)
        .padding(.top, Theme.Spacing.control)
        .padding(.bottom, Theme.Spacing.control)
        .contentShape(Rectangle())
        .gesture(dismissDrag)
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                let height = value.translation.height
                // 横向为主的拖动不算下滑关闭，避免斜滑误触。
                if height > 0 && abs(value.translation.width) > height * 1.2 {
                    dragOffset = 0
                } else {
                    // 向下跟手；向上只给一点橡皮筋阻尼，不把卡片顶出原位。
                    dragOffset = height >= 0 ? height : max(height * 0.25, -24)
                }
            }
            .onEnded { value in
                let height = value.translation.height
                // 过阈值关闭；快甩（预测落点远）也要先有实际下滑距离，
                // 轻微抖动不能误关。没过阈值弹回原位。
                if height > 110
                    || (height > 28
                        && value.predictedEndTranslation.height > 220
                        && abs(value.translation.width) < height * 1.2) {
                    dismiss()
                } else {
                    withAnimation(cardAnimation) { dragOffset = 0 }
                }
            }
    }

    private func dismiss() {
        // 不在这里清 dragOffset：关闭的下滑过渡从当前拖动位置继续，
        // 不跳变；位移在卡片消失后由 onDisappear 清掉。连点关闭
        // 只执行第一次，item 已为空时直接忽略。
        guard item != nil else { return }
        item = nil
    }
}

#if os(iOS)
// MARK: - 通用页入口行与胶囊内容（iOS）

/// 通用页的一个入口行：图标 + 标题 + 箭头（不显示当前状态/预设），
/// 点开对应底部胶囊。字体与箭头沿用原高级调节行原值。
struct GeneralCapsuleEntryRow: View {
    let kind: GeneralCapsuleKind
    @Binding var presented: GeneralCapsuleKind?

    var body: some View {
        Button {
            // 连点同一入口只重复赋值同一值，不叠加呈现。
            presented = kind
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                Image(systemName: kind.systemImage)
                    .foregroundStyle(.primary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)
                Text(kind.title)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
                Spacer(minLength: Theme.Spacing.control)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        // 入口是导航行不是动作按钮：plain 样式避免全局红色 tint
        // 把标题/图标整行染红；颜色在 label 内显式定：
        // 标题图标 primary，箭头与选项值红色。
        .buttonStyle(.plain)
        .accessibilityIdentifier(kind.entryAccessibilityID)
        .accessibilityValue(presented == kind ? "已打开" : "未打开")
        .accessibilityHint("打开底部胶囊")
    }

}

/// 封面入口：与主题同款菜单弹窗（上下箭头），两开关在菜单里打勾，
/// 不进底部胶囊。锁屏全屏封面是 iPhone + iOS 26 功能，条件与原
/// 通用页一致；入口本身也只在 iPhone 上出现（见 GeneralSettingsPage）。
struct GeneralCoverMenuRow: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Menu {
            if #available(iOS 26.0, *) {
                Toggle("锁屏全屏封面", isOn: $settings.lockScreenFullScreenArtworkEnabled)
            }
            Toggle("动态封面", isOn: $settings.motionCoverEnabled)
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                Image(systemName: "photo")
                    .foregroundStyle(.primary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)
                Text("封面")
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
                Spacer(minLength: Theme.Spacing.control)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("generalEntryCover")
        .accessibilityHint("打开封面选项菜单")
    }
}

/// 胶囊内容分发：每个入口的全部原功能都在自己的胶囊里。
struct GeneralCapsuleContent: View {
    let kind: GeneralCapsuleKind
    /// 音效高级调节展开状态放在页面一级，胶囊高度才能随展开长高。
    @Binding var soundAdvancedExpanded: Bool

    var body: some View {
        switch kind {
        case .sound: StudioTuningCapsuleContent(advancedExpanded: $soundAdvancedExpanded)
        case .autoMix: GeneralAutoMixCapsuleContent()
        case .aiStems: GeneralAIStemsCapsuleContent()
        }
    }
}

/// AI 分轨胶囊：开关 + 人声/伴奏滑杆 + 导出混音/导出人声伴奏。
/// 全部状态与管线在 AIStemController（进页暂停主播放、退出恢复，
/// 独立引擎不碰主 deck/Studio/AutoMix）；这里只做呈现与降级：
/// 基本功能优先，进度用系统 ProgressView，不加自定义动画。
private struct GeneralAIStemsCapsuleContent: View {
    @StateObject private var controller = AIStemController()
    @ObservedObject private var modelStore = AIStemModelStore.shared
    @ObservedObject private var player = PlayerService.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            Toggle("启用分轨", isOn: $controller.enabled)
                .frame(maxWidth: .infinity, minHeight: 36)
                .accessibilityIdentifier("aiStemsEnabled")
            if let title = controller.boundTrackTitle {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Divider()
            statusSection
            Divider()
            modelSection
            Divider()
            stemSlider(title: "人声音量", value: $controller.vocalVolume,
                       identifier: "aiStemsVocalVolume")
            stemSlider(title: "伴奏音量", value: $controller.accompanimentVolume,
                       identifier: "aiStemsAccompanimentVolume")
            if controller.phase == .ready {
                playbackControls
            }
            exportButtons
            if let message = controller.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .capsuleContentPadding()
        .onAppear { controller.enter() }
        .onDisappear { controller.exit() }
        .onChange(of: player.currentTrack?.identityKey) { _ in
            controller.handleTrackChange()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background: controller.handleBackground()
            case .active: controller.handleForeground()
            default: break
            }
        }
        .onChange(of: modelStore.state) { state in
            if state.isInstalled { controller.modelDidBecomeReady() }
        }
    }

    // MARK: - 状态区（每个异常都有明确文案与下一步）

    @ViewBuilder
    private var statusSection: some View {
        switch controller.phase {
        case .idle:
            Text(controller.enabled
                 ? "等待模型就绪后开始分离"
                 : "打开开关后，对当前歌曲做人声/伴奏分离")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: Theme.Spacing.control) {
                ProgressView()
                Text("正在检查本地文件…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .noTrack:
            Text("先播放一首歌曲，再打开 AI 分轨")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .notLocal:
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text("这首歌还没有本地文件；流式播放不能直接分轨，请先下载")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("下载这首歌") { controller.downloadTrack() }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .accessibilityIdentifier("aiStemsDownloadTrack")
            }
        case .downloadingTrack(let label):
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.control) {
                    ProgressView()
                    Text("正在下载歌曲：\(label)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if controller.trackDownloadWaitingNetwork {
                    Button("使用当前网络下载") {
                        controller.allowMeteredTrackDownload()
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .accessibilityIdentifier("aiStemsAllowMetered")
                }
            }
        case .separating(let fraction):
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ProgressView(value: fraction)
                    .tint(Theme.accent)
                HStack {
                    Text("正在分离… \(Int(fraction * 100))%")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { controller.cancelSeparation() }
                        .accessibilityIdentifier("aiStemsCancelSeparation")
                }
            }
        case .ready:
            Text("分轨就绪，可播放、调音量或导出")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .failed(let message):
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if controller.canRetry {
                    Button("重试") { controller.retry() }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .accessibilityIdentifier("aiStemsRetry")
                }
            }
        }
        if !controller.engineAvailable {
            Text("当前构建未包含 AI 分离引擎：模型可先下载好，引擎接入后即可分离；已分好的歌曲仍可播放与导出")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("aiStemsEngineUnavailable")
        }
    }

    // MARK: - 模型区（按需下载，不进 IPA）

    @ViewBuilder
    private var modelSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack {
                Text("人声模型（\(AIStemModelSpec.sizeLabel)，按需下载）")
                    .font(.subheadline)
                Spacer()
                modelAction
            }
            switch modelStore.state {
            case .notInstalled:
                Text("尚未下载")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .downloading(let progress):
                ProgressView(value: progress)
                    .tint(Theme.accent)
                Text("正在下载… \(Int(progress * 100))%")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .verifying:
                HStack(spacing: Theme.Spacing.control) {
                    ProgressView()
                    Text("正在校验模型…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            case .installed:
                Text("已下载并校验")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var modelAction: some View {
        switch modelStore.state {
        case .notInstalled, .failed:
            Button("下载") { modelStore.download() }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .accessibilityIdentifier("aiStemsModelDownload")
        case .downloading, .verifying:
            Button("取消") { modelStore.cancelDownload() }
                .accessibilityIdentifier("aiStemsModelCancel")
        case .installed:
            Button("删除") { modelStore.deleteModel() }
                .accessibilityIdentifier("aiStemsModelDelete")
        }
    }

    // MARK: - 滑杆 / 播放 / 导出

    /// 实时滑杆：拖动即改引擎增益（与 Studio 的松手提交不同，
    /// 分轨音量要边听边调）。未就绪时可预调，ready 时应用。
    private func stemSlider(title: LocalizedStringKey, value: Binding<Double>,
                            identifier: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue))%")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: 0...100, step: 1)
                .tint(Theme.accent)
                .accessibilityIdentifier(identifier)
                .accessibilityValue("\(Int(value.wrappedValue))%")
        }
        .disabled(!controller.enabled)
    }

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ProgressView(value: controller.stemDuration > 0
                         ? controller.stemPosition / controller.stemDuration : 0)
                .tint(Theme.accent)
            HStack(spacing: Theme.Spacing.component) {
                Button {
                    controller.toggleStemPlayback()
                } label: {
                    Image(systemName: controller.isStemPlaying
                          ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Theme.accent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("aiStemsPlayPause")
                .accessibilityLabel(Text(controller.isStemPlaying ? "暂停分轨" : "播放分轨"))
                Button {
                    controller.restartStemPlayback()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("aiStemsRestart")
                .accessibilityLabel("从头播放分轨")
                Spacer()
                Text("\(Self.timeLabel(controller.stemPosition)) / \(Self.timeLabel(controller.stemDuration))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var exportButtons: some View {
        HStack(spacing: Theme.Spacing.control) {
            Button {
                controller.exportMix()
            } label: {
                Text("导出混音")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(controller.phase != .ready || controller.isExporting)
            .accessibilityIdentifier("aiStemsExportMix")
            Button {
                controller.exportStems()
            } label: {
                Text("导出人声/伴奏")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.bordered)
            .tint(Theme.accent)
            .disabled(controller.phase != .ready || controller.isExporting)
            .accessibilityIdentifier("aiStemsExportStems")
        }
        .overlay {
            if controller.isExporting {
                ProgressView()
            }
        }
    }

    private static func timeLabel(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
/// 歌曲过渡胶囊：原设置模块全部控件搬入（无缝播放/AutoMix 互斥在
/// SettingsManager 里，偏好在 AutoMixPreferences，逻辑零改动）。
/// AutoMix 打开时胶囊弹性变高、展开内容淡入上浮；模式切换同理。
private struct GeneralAutoMixCapsuleContent: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var preferences = AutoMixPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var expandAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2)
                     : .spring(response: 0.5, dampingFraction: 0.86)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            Toggle(isOn: $settings.gaplessPlaybackEnabled) {
                caption("无缝播放", detail: "提前预载下一首实现零停顿切歌，开启时自动关闭 AutoMix。")
            }
            .accessibilityIdentifier("gaplessPlaybackEnabled")
            Divider()
            Toggle(isOn: $settings.automixEnabled) {
                caption("AutoMix", detail: "在歌曲之间平滑过渡，不再生硬切歌。")
            }
            .accessibilityIdentifier("autoMixEnabled")
            if settings.automixEnabled {
                expandedOptions
                    .transition(reduceMotion ? .opacity
                                : .opacity.combined(with: .move(edge: .top)))
            } else if settings.gaplessPlaybackEnabled {
                Text("当前已开启「无缝播放」，开启 AutoMix 将自动关闭无缝播放。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .capsuleContentPadding()
        .animation(expandAnimation, value: settings.automixEnabled)
        .animation(expandAnimation, value: settings.gaplessPlaybackEnabled)
        .animation(expandAnimation, value: preferences.mode)
        .animation(expandAnimation, value: preferences.tempoMatchingEnabled)
    }

    @ViewBuilder private var expandedOptions: some View {
        Divider()
        GeneralCapsulePickerRow("混音方式", selection: $preferences.mode) {
            ForEach(AutoMixMode.allCases) { Text($0.title).tag($0) }
        }
        if preferences.mode == .smart {
            smartOptions
                .transition(.opacity)
        } else {
            slider("交叉淡化时长", value: $preferences.fixedDuration,
                   in: AutoMixPreferences.fixedDurationRange, step: 1) {
                "\(Int($0)) 秒"
            }
            .transition(.opacity)
        }
        Divider()
        GeneralCapsulePickerRow("淡化曲线", selection: $preferences.fadeCurve) {
            ForEach(AutoMixFadeCurve.allCases) { Text($0.title).tag($0) }
        }
        slider("提前准备", value: $preferences.preloadLeadTime,
               in: AutoMixPreferences.preloadLeadTimeRange, step: 10) {
            "结束前 \(Int($0)) 秒"
        }
        Button("恢复默认设置") { preferences.reset() }
            .tint(Theme.accent)
        Text(footer)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var smartOptions: some View {
        GeneralCapsulePickerRow("过渡长度", selection: $preferences.transitionBars) {
            ForEach(AutoMixTransitionBars.allCases) { Text($0.title).tag($0) }
        }
        GeneralCapsulePickerRow("提前结束", selection: $preferences.tailCutBars) {
            ForEach(AutoMixTailCutBars.allCases) { Text($0.title).tag($0) }
        }
        Toggle(isOn: $preferences.tempoMatchingEnabled) {
            caption("速度匹配", detail: "过渡期间微调速度，让两首歌的节拍对齐。")
        }
        if preferences.tempoMatchingEnabled {
            slider("最大速度调整", value: $preferences.maximumTempoAdjustmentPercent,
                   in: AutoMixPreferences.maximumTempoAdjustmentPercentRange, step: 0.5) {
                $0.formatted(.number.precision(.fractionLength(0...1))) + "%"
            }
            .transition(.opacity)
        }
        Toggle("跳过安静的开头", isOn: $preferences.skipsQuietOpening)
        Toggle(isOn: $preferences.analyzesStreamingTracks) {
            caption("分析在线歌曲", detail: "关闭后只分析已缓存或已下载的歌曲，可节省流量。")
        }
        slider("最低分析置信度", value: $preferences.minimumAnalysisConfidence,
               in: AutoMixPreferences.minimumAnalysisConfidenceRange, step: 0.02) {
            $0.formatted(.percent.precision(.fractionLength(0)))
        }
        GeneralCapsulePickerRow("分析失败时", selection: $preferences.fallbackBehavior) {
            ForEach(AutoMixFallbackBehavior.allCases) { Text($0.title).tag($0) }
        }
    }

    private var footer: String {
        switch preferences.mode {
        case .smart:
            "\(preferences.mode.description)\(preferences.fallbackBehavior.description)"
        case .fixed:
            "\(preferences.mode.description)\(preferences.fadeCurve.description)"
        }
    }

    private func caption(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text(title)
            Text(detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>,
                        in range: ClosedRange<Double>, step: Double,
                        format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
                .tint(Theme.accent)
                .accessibilityValue(format(value.wrappedValue))
        }
    }
}

#endif
