// SPDX-License-Identifier: AGPL-3.0-only
// 「通用」页精简：主题/封面菜单弹窗（上下箭头），播放三开关单独拉出，
// 音效/歌曲过渡进底部胶囊（右箭头；iOS 原生 sheet + 材质背景，
// 深浅色随系统自适应）。呈现层从原「高级调节大卡」泛化而来，
// macOS 外观页的高级调节也走同一呈现层，原表单与功能不动。
import SwiftUI

// MARK: - 通用页胶囊入口

enum GeneralCapsuleKind: Hashable {
    case quality
    case sound
    case autoMix

    var title: LocalizedStringKey {
        switch self {
        case .quality: return "音质"
        case .sound: return "音效"
        case .autoMix: return "歌曲过渡"
        }
    }

    var systemImage: String {
        switch self {
        case .quality: return "hifispeaker"
        case .sound: return "slider.horizontal.3"
        case .autoMix: return "point.topleft.down.to.point.bottomright.curvepath"
        }
    }

    /// 胶囊高度占页面比例：音效内容最长占大半，其余按内容收，
    /// 大字号/横屏时内容在胶囊内部滚动，不裁切功能。
    var heightFraction: CGFloat {
        switch self {
        // 音效收起高级调节时按此比例，高级展开时页面层升到 0.88，
        // 胶囊随展开/收缩弹性长高/变矮，不留大片空玻璃。
        case .quality: return 0.42
        case .sound: return 0.46
        case .autoMix: return 0.78
        }
    }

    var minHeight: CGFloat {
        switch self {
        case .quality: return 300
        case .sound: return 320
        case .autoMix: return 520
        }
    }

    var accessibilityID: String {
        switch self {
        case .quality: return "generalCapsuleQuality"
        case .sound: return "generalCapsuleSound"
        case .autoMix: return "generalCapsuleAutoMix"
        }
    }

    var entryAccessibilityID: String {
        switch self {
        case .quality: return "generalEntryQuality"
        case .sound: return "generalEntrySound"
        case .autoMix: return "generalEntryAutoMix"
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


/// 胶囊下滑位移的独立状态源，见 BottomCapsulePresentation.dragState。
final class CapsuleDragState: ObservableObject {
    @Published var offset: CGFloat = 0
}

/// 只订阅位移的偏移包装：拖动时只有它重绘，卡片内容不重建。
/// 位移按屏幕像素取整，避免亚像素位移让描边/分隔线逐帧明暗抖动。
private struct CapsuleDragOffset: ViewModifier {
    @ObservedObject var state: CapsuleDragState
    let maxOffset: CGFloat
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let clamped = min(state.offset, maxOffset)
        let pixelAligned = (clamped * displayScale).rounded() / displayScale
        content.offset(y: pixelAligned)
    }
}

// MARK: - 底部胶囊呈现（iOS 原生 sheet / macOS 浮层大卡）

/// iOS 用系统原生 sheet 呈现（与打开设置同一套）：下拉跟手、回弹、
/// 关闭判定全由 UIKit 呈现层接管，整张卡是一个图层被系统拖动，
/// 不经过 SwiftUI 每帧状态更新，所以不拖影；sheet 套 sheet 时内层
/// 下滑只关内层，外层设置 sheet 不受影响。高度按入口比例走
/// presentationDetents，展开/收缩时 detent 变化由系统动画过渡。
/// macOS 保留原页面级浮层大卡（抓手区下滑关闭），不动。
/// 对外接口（item/title/heightFraction/minHeight/accessibilityID/
/// cardContent）不变，三处调用点一行不用改。
struct BottomCapsulePresentation<Item: Hashable, CardContent: View>: ViewModifier {
    @Binding var item: Item?
    private let title: (Item) -> LocalizedStringKey
    private let heightFraction: (Item) -> CGFloat
    private let minHeight: (Item) -> CGFloat
    /// 高度会随内容状态变化的入口（音效展开高级调节、AutoMix
    /// 开关/模式）预先声明全部档位：detent 集合不变、只改
    /// selection，系统才能平滑动画过渡高度；临时把唯一 detent
    /// 整个换掉时系统经常直接跳到新高度，像丢帧瞬间开关。
    /// 每档带自己的 minHeight，换算口径与当前档一致，保证当前
    /// 比例必然落在集合里。nil 表示高度固定，只用当前一档。
    private let detentOptions: ((Item) -> [(fraction: CGFloat, minHeight: CGFloat)])?
    private let accessibilityID: (Item) -> String
    private let cardContent: (Item) -> CardContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// 下滑关闭时大卡跟手的位移（只向下，上拉带橡皮筋阻尼）。
    /// 用 @State 只持有引用、不订阅发布：若用 @StateObject，位移每帧
    /// 发布都会让整个 modifier 的 body 重跑（背景+整卡+滚动内容全树
    /// 重新求值提交），跟手掉帧闪烁。只有叶子包装 CapsuleDragOffset
    /// 用 @ObservedObject 订阅，拖动每帧只重绘位移那一层。
    @State private var dragState = CapsuleDragState()
    /// 打开动画期间背景点按不生效：连点入口的第二下落在背景上时
    /// 不能把刚打开的胶囊误关，动画结束才武装背景关闭。
    @State private var backdropArmed = false
    #if os(iOS)
    /// 页面高度，minHeight 换算 detent 比例用。
    @State private var containerHeight: CGFloat = 0
    /// 最近打开的入口快照，关闭动画期间维持 sheet 内容显示。
    @State private var lastPresentedItem: Item?
    /// 当前选中的 detent：内容状态让比例变化时由呈现层动画切档；
    /// 用户手动拖到另一档也记在这里，不与系统打架。打开新入口
    /// 时清掉，回到该入口当前比例，不带上一入口的档位。
    @State private var selectedDetent: PresentationDetent?
    /// 上一次的当前比例，判断这次是展开还是收起（收起要把滚动
    /// 复位到顶部，防内容高度塌掉时 offset 被钳制跳一下）。
    @State private var lastDetentFraction: CGFloat?
    #endif

    init(item: Binding<Item?>,
         title: @escaping (Item) -> LocalizedStringKey,
         heightFraction: @escaping (Item) -> CGFloat = { _ in 0.88 },
         minHeight: @escaping (Item) -> CGFloat = { _ in 300 },
         detentOptions: ((Item) -> [(fraction: CGFloat, minHeight: CGFloat)])? = nil,
         accessibilityID: @escaping (Item) -> String = { _ in "bottomCapsule" },
         @ViewBuilder cardContent: @escaping (Item) -> CardContent) {
        _item = item
        self.title = title
        self.heightFraction = heightFraction
        self.minHeight = minHeight
        self.detentOptions = detentOptions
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
        #if os(iOS)
        nativeSheetBody(content)
        #else
        overlayBody(content)
        #endif
    }

    #if os(iOS)
    /// 原生 sheet 呈现：isPresented 与 item 双向同步，下滑关闭时
    /// 系统把 isPresented 置 false，这里回写 item = nil；关闭按钮
    /// 同样只清 item，走系统收起动画。同一时间只开一个由 item
    /// 单值保证，与原浮层一致。
    private func nativeSheetBody(_ content: Content) -> some View {
        content
            // 量页面高度给 minHeight 换算 detent 比例用；只读尺寸，
            // 不参与布局，旋转/分屏时随页面尺寸更新。
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { containerHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { containerHeight = $0 }
                }
            }
            .onChange(of: item) { newItem in
                // 留一份最近打开的入口快照：关闭动画期间 item 已是
                // nil，sheet 内容靠快照继续显示，不会先变空白再下滑。
                if let newItem {
                    lastPresentedItem = newItem
                    // 新入口不继承上一入口手动拖到的档位与比例记录，
                    // selection 回落到该入口当前比例。
                    selectedDetent = nil
                    lastDetentFraction = nil
                }
            }
            .sheet(isPresented: presentedBinding) {
                if let shownItem = item ?? lastPresentedItem {
                    sheetCard(shownItem)
                }
            }
    }

    private var presentedBinding: Binding<Bool> {
        Binding(
            get: { item != nil },
            set: { if !$0 { item = nil } }
        )
    }

    /// 当前入口的 detent 比例：入口比例与 minHeight 换算比例取大，
    /// 钳在 0.25...0.95，顶部始终留一截系统压暗背景可点按关闭，
    /// 内容超出时在 sheet 内滚动，不裁切功能。
    private func detentFraction(_ item: Item) -> CGFloat {
        clampedDetentFraction(heightFraction(item), minHeight: minHeight(item))
    }

    /// 单档比例换算：入口比例与 minHeight 换算比例取大，
    /// 钳在 0.25...0.95。当前档与预声明各档共用同一口径，
    /// 当前比例必然与集合中某一档逐位相等。
    private func clampedDetentFraction(_ fraction: CGFloat,
                                       minHeight: CGFloat) -> CGFloat {
        let minFraction = containerHeight > 0
            ? minHeight / containerHeight
            : 0
        return min(max(max(fraction, minFraction), 0.25), 0.95)
    }

    /// 预声明的全部档位（去重保序：小屏上 minHeight 可能把两档
    /// 顶成同一比例）。没声明档位的入口只有当前一档。当前比例
    /// 若不在集合里（调用方档位与当前状态对不上）补进去，
    /// selection 永远合法，不让系统落到未知档位。
    private func detentFractions(_ item: Item, current: CGFloat) -> [CGFloat] {
        guard let detentOptions else { return [current] }
        var seen = Set<CGFloat>()
        var fractions = detentOptions(item)
            .map { clampedDetentFraction($0.fraction, minHeight: $0.minHeight) }
            .filter { seen.insert($0).inserted }
        if !fractions.contains(current) { fractions.append(current) }
        return fractions
    }

    /// sheet 内容自带 NavigationStack：源管理折叠胶囊里点插件行
    /// 进详情、返回后 sheet 还在，与原浮层共用页面导航栈的行为
    /// 一致；播放设置三个胶囊无导航链接，多一层栈只提供标题栏。
    private func sheetCard(_ item: Item) -> some View {
        let fraction = detentFraction(item)
        let fractions = detentFractions(item, current: fraction)
        return NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    cardContent(item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 收起时滚动复位的锚点（内容顶部）。
                        .id("bottomCapsuleScrollTop")
                }
                .onAppear { lastDetentFraction = fraction }
                .onChange(of: fraction) { newFraction in
                    let previous = lastDetentFraction
                    lastDetentFraction = newFraction
                    // 内容状态变高/变矮：detent 集合不变，只动画
                    // 切 selection，系统平滑过渡 sheet 高度，
                    // 不再整档替换瞬间跳变。
                    withAnimation(cardAnimation) {
                        selectedDetent = .fraction(newFraction)
                    }
                    // 收起时先把滚动复位到顶部：展开后滚到底部再
                    // 收起，内容高度塌掉会把 offset 钳回合法范围
                    // 猛跳一下；主动滚回顶部与变矮同曲线进行。
                    if let previous, newFraction < previous {
                        withAnimation(cardAnimation) {
                            proxy.scrollTo("bottomCapsuleScrollTop",
                                           anchor: .top)
                        }
                    }
                }
            }
            .navigationTitle(title(item))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭")
                    .accessibilityIdentifier(accessibilityID(item) + "Close")
                }
            }
        }
        // detent 集合预先声明全部档位、保持不变，高度变化只切
        // selection 并带动画，系统平滑过渡；旧写法把唯一 detent
        // 整个换掉，系统经常直接跳到新高度。selection 存状态：
        // 内容状态切档由上方 onChange 写入，用户手动拖到另一档
        // 也记下不打架；未切过档时回落当前比例。固定高度入口
        // 只有一档，下滑直接关闭，与原来一致。
        .presentationDetents(
            Set(fractions.map { PresentationDetent.fraction($0) }),
            selection: Binding(
                get: { selectedDetent ?? .fraction(fraction) },
                set: { selectedDetent = $0 }
            )
        )
        .presentationDragIndicator(.visible)
        .modifier(SheetGlassBackground())
        // sheet 层显式带上原版红色，保证 Picker 上下箭头、开关与
        // 滑杆填充与原行一致（各 Picker 另有显式 tint 兜底）。
        .tint(Theme.accent)
        .id(item)
        .accessibilityIdentifier(accessibilityID(item) + "Card")
    }
    #endif

    /// macOS 原页面级浮层呈现，保持不变。
    private func overlayBody(_ content: Content) -> some View {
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
                if newItem != nil && dragState.offset != 0 {
                    withAnimation(cardAnimation) { dragState.offset = 0 }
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

    /// 背景是两层液态玻璃的第一层：thinMaterial 磨砂模糊透出下层
    /// 页面内容，再叠一层低透明度暗色统一色调，不是半透明纯色、
    /// 更不是不透明底色。铺满安全区（盖住导航栏与底部边缘，不留
    /// 上下色带）。点背景关闭；拖动中背景恒定不淡出（淡出会让
    /// 模糊副本与透出的清晰原件错位成双影），淡出只走关闭时的
    /// .transition(.opacity)。
    private func backdrop(_ item: Item) -> some View {
        Button {
            // 打开动画期间吞掉点按但不关闭，防连点入口误关；
            // 不用 .disabled，禁用态会把背景一起变淡。
            if backdropArmed { dismiss() }
        } label: {
            Rectangle()
                .fill(.thinMaterial)
                .overlay {
                    Color.black.opacity(colorScheme == .dark ? 0.18 : 0.08)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .ignoresSafeArea()
        .accessibilityLabel(Text("关闭") + Text(title(item)))
        .accessibilityIdentifier(accessibilityID(item) + "Backdrop")
    }

    private func card(_ item: Item, in proxy: GeometryProxy) -> some View {
        // 左右只留 12pt 小边距；大屏封顶宽度居中，拉杆不被拉得过散。
        let width = min(max(proxy.size.width - 24, 0), 620)
        // 底部浮起小边距；若页面底部还有播放栏等 chrome 占着安全区，
        // 再往上让开，避免大卡被 chrome 压住。
        let bottomMargin = 12 + max(0, proxy.safeAreaInsets.bottom - 34)
        // 高度按入口内容比例占页面，顶部留一截背景可点按关闭；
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
        // 胶囊是两层液态玻璃的第二层：compatGlass（iOS 26 原生
        // glassEffect，旧系统 ultraThinMaterial 磨砂 + 半透明面 +
        // 边缘高光），透出背景层，不是不透明底色。不另加阴影，
        // 阴影会在卡下形成一条额外色带。
        .compatGlass(in: shape)
        .clipShape(shape)
        .padding(.bottom, bottomMargin)
        .modifier(CapsuleDragOffset(state: dragState, maxOffset: max(height - 80, 0)))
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
            dragState.offset = 0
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
                        // 不带底色圆，胶囊内不再叠一层颜色。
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
                // minimumDistance 触发时 translation 已约 8pt，起手先
                // 减掉这段，卡片从原位平滑跟手、不先跳一下。
                let rawHeight = value.translation.height
                let height = rawHeight >= 0 ? max(rawHeight - 8, 0)
                                             : min(rawHeight + 8, 0)
                if height > 0 {
                    // 横向为主的拖动不算下滑关闭，避免斜滑误触；不直接
                    // 清零（会瞬间弹回闪一下），按横向超出程度平滑衰减，
                    // 边界处与全跟手连续。
                    let width = abs(value.translation.width)
                    let factor = width > 0 ? min(1, height * 1.2 / width) : 1
                    dragState.offset = height * factor
                } else {
                    // 向上只给一点橡皮筋阻尼，不把卡片顶出原位。
                    dragState.offset = max(height * 0.25, -24)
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
                    withAnimation(cardAnimation) { dragState.offset = 0 }
                }
            }
    }

    private func dismiss() {
        // 不在这里清位移：关闭的下滑过渡从当前拖动位置继续，
        // 不跳变；位移在卡片消失后由 onDisappear 清掉。连点关闭
        // 只执行第一次，item 已为空时直接忽略。
        guard item != nil else { return }
        item = nil
    }
}

#if os(iOS)
/// 原生 sheet 的玻璃背景：16.4+ 用 presentationBackground 材质 +
/// 32 圆角（与原浮卡一致）；16.0–16.3 无此 API，退回普通材质
/// 背景，系统默认圆角。背景压暗由系统呈现层负责，不再自画
/// thinMaterial 背景层——拖动全程只有系统一个图层在动。
private struct SheetGlassBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content
                .presentationBackground(Theme.barMaterial)
                .presentationCornerRadius(32)
        } else {
            content.background(Theme.barMaterial)
        }
    }
}
#endif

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
        // 标题在 Menu 外、Menu 标签只剩右侧箭头区：
        // 系统按标签 frame 锚定弹窗，标签占满整行时弹窗居中，
        // 收窄到箭头处后与主题 Picker 一样靠右原地打开。
        HStack(spacing: Theme.Spacing.control) {
            Text("封面")
                .foregroundStyle(.primary)
                .layoutPriority(1)
            Spacer(minLength: Theme.Spacing.control)
            Menu {
                if #available(iOS 26.0, *) {
                    Toggle("锁屏全屏封面", isOn: $settings.lockScreenFullScreenArtworkEnabled)
                        .tint(Theme.accent)
                }
                Toggle("动态封面", isOn: $settings.motionCoverEnabled)
                    .tint(Theme.accent)
            } label: {
                // palette 渲染不受 Menu tint 覆盖，箭头保持红色；
                // 宽点击区靠右对齐，锚点仍落在箭头处。
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 56, alignment: .trailing)
                    .contentShape(Rectangle())
                    .accessibilityHidden(true)
            }
            .menuIndicator(.hidden)
            .accessibilityIdentifier("generalEntryCover")
            .accessibilityLabel("封面")
            .accessibilityHint("打开封面选项菜单")
        }
    }
}

/// 胶囊内容分发：每个入口的全部原功能都在自己的胶囊里。
struct GeneralCapsuleContent: View {
    let kind: GeneralCapsuleKind
    /// 音效高级调节展开状态放在页面一级，胶囊高度才能随展开长高。
    @Binding var soundAdvancedExpanded: Bool

    var body: some View {
        switch kind {
        case .quality: GeneralQualityCapsuleContent()
        case .sound: StudioTuningCapsuleContent(advancedExpanded: $soundAdvancedExpanded)
        case .autoMix: GeneralAutoMixCapsuleContent()
        }
    }
}

/// 音质胶囊：原音质与缓存页的播放音质组搬入（Wi-Fi/移动网络
/// 两个 Picker 红色上下箭头 + 优先全景声），绑定不变。
private struct GeneralQualityCapsuleContent: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            GeneralCapsulePickerRow("Wi-Fi 播放音质", selection: $settings.wifiPlaybackQuality) {
                ForEach(PlaybackQualityLevel.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
            Divider()
            GeneralCapsulePickerRow("移动网络播放音质", selection: $settings.cellularPlaybackQuality) {
                ForEach(PlaybackQualityLevel.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
            Divider()
            Toggle(isOn: $settings.preferSpatialAudio) {
                Label("优先全景声", systemImage: "headphones")
            }
            .accessibilityIdentifier("preferSpatialAudio")
            Text("按当前网络环境自动选择期望音质；音源达不到期望音质时，自动选用可播放的最高音质。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .capsuleContentPadding()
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
                // 与高级调节一致只淡入淡出：整块 .move 平移会穿过
                // 上面的开关行重叠，高度交给 detent 动画。
                expandedOptions
                    .transition(.opacity)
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
