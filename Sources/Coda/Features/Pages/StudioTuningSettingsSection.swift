// SPDX-License-Identifier: AGPL-3.0-only
// 放置位置：Sources/Coda/Features/Pages/StudioTuningSettingsSection.swift
// 嵌入设置「通用」页（GeneralSettingsPage）：开关、预设 Picker 与「高级调节」
// 行留在 grouped Form 里（系统 Picker、红色上下箭头、字体与动画均为源码原值）。
// 点「高级调节」从页面底部升起一张大卡（sheet 式浮层，不是原地展开、没有
// popover 小箭头）：左右只留小边距，全部高级功能在大卡内部滚动，不拉长通用
// 页；背景是原界面的毛玻璃、不变暗，下滑卡片顶部或点背景关闭。均衡器为
// 10 根竖直柱状拉杆（dB 在拉杆上方、频段在下方），其余滑杆保持横向滑杆
// 原样，选项保持系统 Picker。深浅色走系统 Form、Theme 与 compatGlass，
// 不写死颜色。呈现层只改外观与手势，绑定/预设/持久化/DSP 不动。
import SwiftUI

struct StudioTuningSettingsSection: View {
    /// 大卡是否打开。状态放在通用页一级，浮层才能盖满整页而不是锚定行内。
    @Binding var advancedPresented: Bool
    @ObservedObject private var controller = StudioTuningController.shared
    /// Presets grouped once, not re-filtered on every body evaluation
    /// (slider drags re-evaluate this section constantly).
    private static let groupedPresets: [(category: AudioEffectCategory, presets: [AudioEffectPreset])] =
        AudioEffectCategory.allCases.filter { $0 != .custom }.map { category in
            (category, AudioEffectPreset.builtInPresets.filter { $0.category == category })
        }

    var body: some View {
        Section {
            Toggle("Studio 调音", isOn: $controller.enabled)
                .accessibilityIdentifier("studioTuningEnabled")
                .onChange(of: controller.enabled) { enabled in
                    // 关掉调音时高级调节行随之消失，大卡不能留着悬空。
                    if !enabled { advancedPresented = false }
                }
            if controller.enabled {
                Picker("预设", selection: $controller.presetID) {
                    Text(AudioEffectPreset.flat.name).tag(AudioEffectPreset.flat.id)
                    ForEach(Self.groupedPresets, id: \.category) { group in
                        Section(group.category.rawValue) {
                            ForEach(group.presets) { preset in
                                Text(preset.name).tag(preset.id)
                            }
                        }
                    }
                    Text("自定义").tag(StudioTuningController.customID)
                }
                Button {
                    advancedPresented = true
                } label: {
                    HStack {
                        Text("高级调节")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("studioTuningAdvanced")
                .accessibilityValue(advancedPresented ? "已打开" : "未打开")
            }
        } header: {
            Text("音效")
        }
    }
}

// MARK: - 高级调节大卡呈现（底部升起、毛玻璃背景不变暗）

/// 把高级调节大卡挂到通用页一级：背景是原界面的毛玻璃（不变暗），大卡从
/// 底部带轻微弹性升起、关闭反向下滑；下滑卡片顶部或点背景关闭。原生
/// sheet 做不到不变暗 + 左右小边距的浮卡，所以用页面级浮层；尺寸全部按
/// 页面实际大小算，小屏/横屏/iPad/Mac 都不裁切、不溢出，内容内部滚动。
/// iOS 16.0 起可用（不用 16.4 的 presentationBackground 等新 API）。
struct StudioTuningAdvancedPresentation<CardContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder var cardContent: () -> CardContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// 下滑关闭时大卡跟手的位移（只向下，上拉带橡皮筋阻尼）。
    @State private var dragOffset: CGFloat = 0

    init(isPresented: Binding<Bool>, @ViewBuilder cardContent: @escaping () -> CardContent) {
        _isPresented = isPresented
        self.cardContent = cardContent
    }

    /// 升起/收起共用同一条轻微弹性曲线，关闭即反向下滑。
    private var cardAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2)
                     : .spring(response: 0.45, dampingFraction: 0.84)
    }

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { proxy in
                ZStack(alignment: .bottom) {
                    if isPresented {
                        backdrop
                            .transition(.opacity)
                        card(in: proxy)
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .animation(cardAnimation, value: isPresented)
            // 关闭时浮层是空的，绝不能挡住通用页本身的触摸；关闭动画
            // 期间也不再接收点按，避免重复关闭。
            .allowsHitTesting(isPresented)
            .onChange(of: isPresented) { presented in
                // 关闭动画中途又打开时，把残留的下滑位移弹回原位，
                // 大卡不能停在半路。
                if presented && dragOffset != 0 {
                    withAnimation(cardAnimation) { dragOffset = 0 }
                }
            }
        }
    }

    /// 原界面的毛玻璃：只模糊、不变暗，深浅色随系统 material 自适应。
    /// 点背景关闭。下滑大卡时背景随之变淡，松手关闭则继续淡出。
    private var backdrop: some View {
        Button {
            dismiss()
        } label: {
            backdropFill
                .opacity(1 - Double(min(max(dragOffset, 0) / 500, 0.5)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭高级调节")
        .accessibilityIdentifier("studioTuningAdvancedBackdrop")
    }

    @ViewBuilder
    private var backdropFill: some View {
        if reduceTransparency {
            Rectangle().fill(Platform.windowBackgroundColor)
        } else {
            Rectangle().fill(.thinMaterial)
        }
    }

    private func card(in proxy: GeometryProxy) -> some View {
        // 左右只留 12pt 小边距；大屏封顶宽度居中，拉杆不被拉得过散。
        let width = min(max(proxy.size.width - 24, 0), 620)
        // 底部浮起小边距；若页面底部还有播放栏等 chrome 占着安全区，
        // 再往上让开，避免大卡被 chrome 压住。
        let bottomMargin = 12 + max(0, proxy.safeAreaInsets.bottom - 34)
        // 高度占页面大半，顶部留一截毛玻璃背景可点按关闭；横屏/小屏
        // 按比例缩，内容内部滚动，不裁切。底部让开 chrome 后高度
        // 还要再钳一层，否则横屏小高时卡顶会溢出页面、抓手被裁。
        let height = min(max(proxy.size.height * 0.88, 0), 780,
                         max(proxy.size.height - bottomMargin - 24, 0))
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        return VStack(spacing: 0) {
            cardHeader
            Divider()
                .padding(.horizontal, Theme.Spacing.phonePage)
            cardContent()
        }
        .frame(width: width, height: height)
        // 卡内透明缝隙的点按也归卡片，不穿透到背景误关闭。
        .contentShape(shape)
        .clipShape(shape)
        .compatGlass(in: shape)
        .shadow(color: .black.opacity(0.18), radius: 28, y: 10)
        .padding(.bottom, bottomMargin)
        .offset(y: dragOffset)
        // 大卡是独立呈现层，显式带上原版红色，保证 Picker 上下箭头、
        // 滑杆填充与通用页原行一致。
        .tint(Theme.accent)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("studioTuningAdvancedCard")
        .accessibilityAction(.escape) { dismiss() }
        .onDisappear {
            // 关闭动画走完后清掉下滑位移，下次打开从原位升起。
            // 滑杆/拉杆的草稿提交在各自的 onDisappear 里，不受影响。
            dragOffset = 0
        }
    }

    /// 卡片顶部：抓手 + 标题 + 关闭按钮，整条可下滑拖动关闭。
    /// 拖动区在滚动区之外，不和内部滚动、滑杆抢手势。
    private var cardHeader: some View {
        VStack(spacing: Theme.Spacing.small) {
            Capsule()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 36, height: 5)
                .accessibilityHidden(true)
            HStack {
                Text("高级调节")
                    .font(Theme.Typography.cardTitle)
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
                .accessibilityIdentifier("studioTuningAdvancedClose")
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
                // 向下跟手；向上只给一点橡皮筋阻尼，不把卡片顶出原位。
                dragOffset = height >= 0 ? height : max(height * 0.25, -24)
            }
            .onEnded { value in
                if value.translation.height > 110
                    || value.predictedEndTranslation.height > 220 {
                    dismiss()
                } else {
                    withAnimation(cardAnimation) { dragOffset = 0 }
                }
            }
    }

    private func dismiss() {
        // 不在这里清 dragOffset：关闭的下滑过渡从当前拖动位置继续，
        // 不跳变；位移在卡片消失后由 onDisappear 清掉。
        isPresented = false
    }
}

// MARK: - 高级调节大卡内容（内部滚动，全部功能不压缩）

struct StudioTuningAdvancedCard: View {
    @ObservedObject private var controller = StudioTuningController.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.group + Theme.Spacing.small) {
                cardSection {
                    HStack(alignment: .firstTextBaseline) {
                        cardHeader("均衡器")
                        Spacer()
                        Text("dB")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(AudioEffectPreset.bandLabels.enumerated()), id: \.offset) { index, label in
                            StudioEQFader(label: label, value: eqBinding(index))
                        }
                    }
                    slider("前级增益", value: floatBinding(\.preampDB), in: -12...6, step: 0.5) {
                        String(format: "%+.1f dB", $0)
                    }
                    Button("EQ 归零") {
                        controller.editCustom { $0.eqGains = [Float](repeating: 0, count: 10); $0.preampDB = 0 }
                    }
                    .foregroundStyle(Theme.accent)
                    .frame(minHeight: 36, alignment: .leading)
                }

                Divider()

                cardSection {
                    cardHeader("空间与混响")
                    pickerRow("混响", selection: reverbBinding) {
                        ForEach(AudioReverbKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if controller.preset.reverbKind != .off {
                        slider("混响混合", value: floatBinding(\.reverbWetMix), in: 0...100, step: 1) {
                            "\(Int($0))%"
                        }
                    }
                    pickerRow("空间模式", selection: spatialBinding) {
                        ForEach(AudioSpatialMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if controller.preset.spatialMode != .off {
                        slider("空间深度", value: floatBinding(\.spatialDepth), in: 0...1, step: 0.01) {
                            $0.formatted(.percent.precision(.fractionLength(0)))
                        }
                    }
                    slider("声场宽度", value: floatBinding(\.stereoWidth), in: 0...2, step: 0.01) {
                        String(format: "%.2f×", $0)
                    }
                }

                Divider()

                cardSection {
                    cardHeader("音色")
                    slider("低频增强", value: floatBinding(\.bassPunch), in: 0...1, step: 0.01) {
                        $0.formatted(.percent.precision(.fractionLength(0)))
                    }
                    slider("细节激励", value: floatBinding(\.detailExciter), in: 0...1, step: 0.01) {
                        $0.formatted(.percent.precision(.fractionLength(0)))
                    }
                    slider("胆机温暖", value: floatBinding(\.tubeWarmth), in: 0...1, step: 0.01) {
                        $0.formatted(.percent.precision(.fractionLength(0)))
                    }
                    slider("瞬态清晰", value: floatBinding(\.transientClarity), in: 0...1, step: 0.01) {
                        $0.formatted(.percent.precision(.fractionLength(0)))
                    }
                    pickerRow("动态", selection: dynamicsBinding) {
                        ForEach(DynamicsMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button("恢复默认设置", role: .destructive) { controller.resetCustom() }
                        .frame(minHeight: 36, alignment: .leading)
                }
            }
            .padding(.horizontal, Theme.Spacing.phonePage)
            .padding(.top, Theme.Spacing.component)
            .padding(.bottom, Theme.Spacing.group)
        }
    }

    private func cardSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            content()
        }
    }

    private func cardHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(Theme.Typography.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// 选项行：标题左、系统 Picker（menu 样式，值 + 红色上下箭头）右，
    /// 与原 Form 行一致。
    private func pickerRow<Selection: Hashable, Content: View>(
        _ title: LocalizedStringKey, selection: Binding<Selection>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: selection, content: content)
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel(Text(title))
        }
        .frame(minHeight: 36)
    }

    // MARK: - Bindings（改动即切自定义，以当前预设为底）

    private func eqBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { Double(controller.preset.eqGains.indices.contains(index) ? controller.preset.eqGains[index] : 0) },
            set: { value in
                controller.editCustom {
                    if $0.eqGains.count < 10 { $0.eqGains += [Float](repeating: 0, count: 10 - $0.eqGains.count) }
                    $0.eqGains[index] = Float(value)
                }
            })
    }

    private func floatBinding(_ keyPath: WritableKeyPath<AudioEffectPreset, Float>) -> Binding<Double> {
        Binding(
            get: { Double(controller.preset[keyPath: keyPath]) },
            set: { value in controller.editCustom { $0[keyPath: keyPath] = Float(value) } })
    }

    private var reverbBinding: Binding<AudioReverbKind> {
        Binding(get: { controller.preset.reverbKind },
                set: { value in
                    // 混响混合滑杆随选项条件显示，沿用原快速动画。
                    withAnimation(AppAnimation.quick) {
                        controller.editCustom { $0.reverbKind = value }
                    }
                })
    }

    private var spatialBinding: Binding<AudioSpatialMode> {
        Binding(get: { controller.preset.spatialMode },
                set: { value in
                    withAnimation(AppAnimation.quick) {
                        controller.editCustom { $0.spatialMode = value }
                    }
                })
    }

    private var dynamicsBinding: Binding<DynamicsMode> {
        Binding(get: { controller.preset.dynamicsMode },
                set: { value in controller.editCustom { $0.dynamicsMode = value } })
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, format: @escaping (Double) -> String) -> some View {
        StudioSliderRow(title: title, value: value, range: range, step: step, format: format)
    }
}

/// One vertical EQ fader (−12…+12 dB, step 0.5): dB value above, band label
/// below. Like `StudioSliderRow` it only drafts while dragging and commits
/// on release, so a drag does not re-encode/persist the custom preset per
/// tick. The drag is high-priority so starting on a fader adjusts it
/// instead of scrolling the card; scrolling still works from anywhere
/// else in the card.
private struct StudioEQFader: View {
    let label: String
    let value: Binding<Double>
    @State private var draft: Double?

    private static let trackHeight: CGFloat = 168
    private static let thumbDiameter: CGFloat = 22

    var body: some View {
        let shown = draft ?? value.wrappedValue
        VStack(spacing: Theme.Spacing.small) {
            // dB 在拉杆上方完整显示：窄屏时先缩字号，不裁切、不换行。
            Text(String(format: "%+.1f", shown))
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            track(shown: shown)
            Text(label)
                .font(Theme.Typography.badge)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) Hz")
        .accessibilityValue(String(format: "%+.1f dB", shown))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                value.wrappedValue = min(12, value.wrappedValue + 0.5)
            case .decrement:
                value.wrappedValue = max(-12, value.wrappedValue - 0.5)
            @unknown default:
                break
            }
        }
        .onDisappear {
            // Dismissing the card mid-drag must not lose the adjustment.
            if let draft { value.wrappedValue = draft }
            draft = nil
        }
    }

    private func track(shown: Double) -> some View {
        let travel = Self.trackHeight - Self.thumbDiameter
        let fraction = CGFloat((shown + 12) / 24)
        let thumbY = Self.thumbDiameter / 2 + (1 - fraction) * travel
        let centerY = Self.trackHeight / 2
        return ZStack {
            Capsule()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 6, height: Self.trackHeight)
            // 填充从 0 dB 中点到拉杆位置，上下同为原版红色。
            Capsule()
                .fill(Theme.accent)
                .frame(width: 6, height: max(6, abs(thumbY - centerY)))
                .offset(y: (thumbY + centerY) / 2 - centerY)
            Rectangle()
                .fill(Color.primary.opacity(0.25))
                .frame(width: 14, height: 1)
            Circle()
                .fill(Color.white)
                .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .overlay {
                    Circle().strokeBorder(Color.primary.opacity(0.08))
                }
                .offset(y: thumbY - centerY)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.trackHeight)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    let fraction = 1 - (gesture.location.y - Self.thumbDiameter / 2) / travel
                    let raw = Double(min(12, max(-12, fraction * 24 - 12)))
                    draft = (raw * 2).rounded() / 2
                }
                .onEnded { _ in
                    if let draft { value.wrappedValue = draft }
                    draft = nil
                }
        )
    }
}

/// One slider row that commits on release. Writing through on every tick
/// re-encoded the custom preset to UserDefaults, broadcast to every deck and
/// re-evaluated the whole settings section per tick, which stuttered the
/// settings scroll/drag. While editing only this row's draft changes.
private struct StudioSliderRow: View {
    let title: LocalizedStringKey
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    @State private var draft: Double?

    var body: some View {
        let shown = draft ?? value.wrappedValue
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack {
                Text(title)
                Spacer()
                Text(format(shown))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: Binding(get: { shown }, set: { draft = $0 }),
                   in: range, step: step) { editing in
                if editing {
                    draft = value.wrappedValue
                } else if let draft {
                    value.wrappedValue = draft
                    self.draft = nil
                }
            }
            .accessibilityValue(format(shown))
        }
        .onDisappear {
            // Dismissing the card mid-drag must not lose the adjustment.
            if let draft { value.wrappedValue = draft }
            draft = nil
        }
    }
}
