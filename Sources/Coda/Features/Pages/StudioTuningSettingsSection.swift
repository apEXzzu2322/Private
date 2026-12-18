// SPDX-License-Identifier: AGPL-3.0-only
// 放置位置：Sources/Coda/Features/Pages/StudioTuningSettingsSection.swift
// iOS「通用」页点「音效」入口进单个底部胶囊大卡（不套胶囊）：Studio 开关、
// 预设 Picker 与「高级调节」都在同一胶囊内，高级调节在胶囊内展开/收缩
// （弹性动画、箭头旋转），全部高级功能随胶囊内部滚动。macOS 外观页仍用
// grouped Form 里的 StudioTuningSettingsSection + 高级调节大卡，原样保留。
// 胶囊呈现层在 GeneralSettingsCapsule.swift（背景毛玻璃不变暗、抓手区下滑
// 关闭）。系统 Picker、红色上下箭头、字体与动画均为源码原值；均衡器为
// 10 根竖直柱状拉杆（dB 在拉杆上方、频段在下方），其余滑杆保持横向滑杆
// 原样。深浅色走 Theme 与 compatGlass，不写死颜色。呈现层只改外观与
// 手势，绑定/预设/持久化/DSP 不动。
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
                .tint(Theme.accent)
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

/// iOS 音效胶囊内容：单胶囊不套胶囊。开关关时预设/高级调节行随之
/// 收起、展开状态复位，胶囊本身不悬空；高级调节在胶囊内展开，
/// 全部控件随胶囊滚动，不再升起第二张大卡。
struct StudioTuningCapsuleContent: View {
    @ObservedObject private var controller = StudioTuningController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 展开状态由通用页持有：胶囊高度随展开/收缩，关胶囊再打开
    /// 保持原展开状态，关 Studio 开关时在下方复位。
    @Binding var advancedExpanded: Bool
    /// Presets grouped once, as in `StudioTuningSettingsSection`.
    private static let groupedPresets: [(category: AudioEffectCategory, presets: [AudioEffectPreset])] =
        AudioEffectCategory.allCases.filter { $0 != .custom }.map { category in
            (category, AudioEffectPreset.builtInPresets.filter { $0.category == category })
        }

    /// 展开/收缩共用轻微弹性曲线；Reduce Motion 时降级为短淡入淡出。
    private var expandAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15)
                     : .spring(response: 0.45, dampingFraction: 0.82)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            Toggle("Studio 调音", isOn: $controller.enabled)
                .frame(maxWidth: .infinity, minHeight: 36)
                .accessibilityIdentifier("studioTuningEnabled")
                .onChange(of: controller.enabled) { enabled in
                    // 关掉调音时高级调节随行一起收起并复位展开状态，
                    // 再打开不会停在半展开的悬空状态。
                    if !enabled { advancedExpanded = false }
                }
            if controller.enabled {
                GeneralCapsulePickerRow("预设", selection: $controller.presetID) {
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
                Divider()
                Button {
                    withAnimation(expandAnimation) { advancedExpanded.toggle() }
                } label: {
                    HStack {
                        Text("高级调节")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(advancedExpanded ? 90 : 0))
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("studioTuningAdvanced")
                .accessibilityValue(advancedExpanded ? "已展开" : "已收起")
                .accessibilityHint(advancedExpanded ? "收起高级调节" : "展开高级调节")
                if advancedExpanded {
                    // 只淡入淡出，不整块平移：高级调节上千 pt 高，
                    // .move(edge: .top) 会让它平移穿过上面的预设/
                    // 高级调节行和标题区，重叠且像丢帧瞬间开关。
                    // 高度变化交给 sheet 的 detent 动画（见呈现层）。
                    StudioTuningAdvancedControls()
                        .transition(.opacity)
                }
            }
        }
        .capsuleContentPadding()
        // 开关切换时预设/高级调节行弹性收放；展开动画由按钮的
        // withAnimation 驱动，两者互不抢同一条曲线。
        .animation(expandAnimation, value: controller.enabled)
    }
}

// MARK: - 高级调节内容（胶囊内滚动，全部功能不压缩）

/// macOS 高级调节大卡内容：滚动与内边距由胶囊呈现层统一提供。
struct StudioTuningAdvancedCard: View {
    var body: some View {
        StudioTuningAdvancedControls()
            .capsuleContentPadding()
    }
}

/// 高级调节全部控件：iOS 在音效胶囊内展开、macOS 在大卡内，
/// 同一份控件与绑定，功能不分叉。
struct StudioTuningAdvancedControls: View {
    @ObservedObject private var controller = StudioTuningController.shared

    var body: some View {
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
                GeneralCapsulePickerRow("混响", selection: reverbBinding) {
                    ForEach(AudioReverbKind.allCases) { Text($0.rawValue).tag($0) }
                }
                if controller.preset.reverbKind != .off {
                    slider("混响混合", value: floatBinding(\.reverbWetMix), in: 0...100, step: 1) {
                        "\(Int($0))%"
                    }
                }
                GeneralCapsulePickerRow("空间模式", selection: spatialBinding) {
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
                GeneralCapsulePickerRow("动态", selection: dynamicsBinding) {
                    ForEach(DynamicsMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Button("恢复默认设置", role: .destructive) { controller.resetCustom() }
                    .frame(minHeight: 36, alignment: .leading)
            }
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
struct StudioSliderRow: View {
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
