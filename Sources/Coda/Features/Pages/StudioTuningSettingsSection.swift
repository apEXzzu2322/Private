// SPDX-License-Identifier: AGPL-3.0-only
// 放置位置：Sources/Coda/Features/Pages/StudioTuningSettingsSection.swift
// 嵌入设置「通用」页（GeneralSettingsPage）：开关、预设 Picker 与「高级调节」
// 行留在 grouped Form 里（系统 Picker、红色上下箭头、字体与动画均为源码原值）；
// 点「高级调节」在该行下方弹出一个大圆角液态玻璃胶囊（popover），全部高级
// 功能在胶囊内部滚动，不拉长通用页。均衡器在胶囊内为 10 根竖直柱状拉杆
// （dB 在拉杆上方、频段在下方），其余滑杆保持横向滑杆原样，选项保持系统
// Picker。深浅色走系统 Form、Theme 与 compatGlass，不写死颜色。
import SwiftUI

struct StudioTuningSettingsSection: View {
    @ObservedObject private var controller = StudioTuningController.shared
    /// Presets grouped once, not re-filtered on every body evaluation
    /// (slider drags re-evaluate this section constantly).
    private static let groupedPresets: [(category: AudioEffectCategory, presets: [AudioEffectPreset])] =
        AudioEffectCategory.allCases.filter { $0 != .custom }.map { category in
            (category, AudioEffectPreset.builtInPresets.filter { $0.category == category })
        }
    /// 「高级调节」胶囊是否弹出（锚定在该行下方，不原地展开）。
    @State private var advancedPresented = false

    var body: some View {
        Section {
            Toggle("Studio 调音", isOn: $controller.enabled)
                .accessibilityIdentifier("studioTuningEnabled")
                .onChange(of: controller.enabled) { enabled in
                    // 关掉调音时高级调节行随之消失，胶囊不能留着悬空。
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
                    withAnimation(AppAnimation.quick) { advancedPresented = true }
                } label: {
                    HStack {
                        Text("高级调节")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(advancedPresented ? 90 : 0))
                            .animation(AppAnimation.quick, value: advancedPresented)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("studioTuningAdvanced")
                .accessibilityValue(advancedPresented ? "已展开" : "已收起")
                .popover(isPresented: $advancedPresented,
                         attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    advancedCapsule
                        .modifier(AdvancedCapsulePresentation())
                }
            }
        } header: {
            Text("音效")
        }
    }

    // MARK: - 高级调节胶囊（内部滚动，全部功能不压缩）

    private var advancedCapsule: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.group) {
                capsuleSection {
                    HStack(alignment: .firstTextBaseline) {
                        capsuleHeader("均衡器")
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
                }

                capsuleSection {
                    capsuleHeader("空间与混响")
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

                capsuleSection {
                    capsuleHeader("音色")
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
                }
            }
            .padding(Theme.Spacing.component)
        }
        .frame(width: 344, height: 480)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .compatGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
        // 胶囊是独立呈现层，显式带上原版红色，保证 Picker 上下箭头、
        // 滑杆填充与通用页原行一致。
        .tint(Theme.accent)
        .accessibilityIdentifier("studioTuningAdvancedCapsule")
    }

    private func capsuleSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            content()
        }
    }

    private func capsuleHeader(_ title: LocalizedStringKey) -> some View {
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

/// 紧凑宽度下也保持 popover 胶囊（贴近行下方），而不是升成底部 sheet；
/// 背景透明，让胶囊自身的液态玻璃显形。旧系统走系统默认呈现。
private struct AdvancedCapsulePresentation: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            content
                .presentationCompactAdaptation(.popover)
                .presentationBackground(.clear)
        } else {
            content
        }
    }
}

/// One vertical EQ fader (−12…+12 dB, step 0.5): dB value above, band label
/// below. Like `StudioSliderRow` it only drafts while dragging and commits
/// on release, so a drag does not re-encode/persist the custom preset per
/// tick. The drag is high-priority so starting on a fader adjusts it
/// instead of scrolling the capsule; scrolling still works from anywhere
/// else in the capsule.
private struct StudioEQFader: View {
    let label: String
    let value: Binding<Double>
    @State private var draft: Double?

    private static let trackHeight: CGFloat = 150
    private static let thumbDiameter: CGFloat = 22

    var body: some View {
        let shown = draft ?? value.wrappedValue
        VStack(spacing: Theme.Spacing.tight) {
            Text(String(format: "%+.1f", shown))
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            track(shown: shown)
            Text(label)
                .font(Theme.Typography.badge)
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
            // Dismissing the capsule mid-drag must not lose the adjustment.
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
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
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
            // Dismissing the capsule mid-drag must not lose the adjustment.
            if let draft { value.wrappedValue = draft }
            draft = nil
        }
    }
}
