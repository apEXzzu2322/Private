// SPDX-License-Identifier: AGPL-3.0-only
// 放置位置：Sources/Coda/Features/Pages/StudioTuningSettingsSection.swift
// 嵌入设置「通用」页（GeneralSettingsPage），排版与 AutoMixSettingsSection /
// GeneralSettingsPage 一致：SettingsPageForm 的 grouped Section、caption 开关
// （标题 + Theme.Typography.caption 次级说明）、Picker 行、滑杆行
// （标题左、数值右 secondary monospacedDigit、Slider 在下，间距 Theme.Spacing.tight）。
// 深浅色全部走系统 Form 与 Theme，不写死颜色。
import SwiftUI

struct StudioTuningSettingsSection: View {
    @ObservedObject private var controller = StudioTuningController.shared
    /// Presets grouped once, not re-filtered on every body evaluation
    /// (slider drags re-evaluate this section constantly).
    private static let groupedPresets: [(category: AudioEffectCategory, presets: [AudioEffectPreset])] =
        AudioEffectCategory.allCases.filter { $0 != .custom }.map { category in
            (category, AudioEffectPreset.builtInPresets.filter { $0.category == category })
        }
    /// 均衡器/空间与混响/音色默认折叠，点「高级调节」才展开滑杆。
    @State private var advancedExpanded = false

    var body: some View {
        Section {
            Toggle(isOn: $controller.enabled) {
                caption("Studio 调音", detail: "10 段 EQ、混响、空间音色与限幅，来自 91vrvd/Coda（AGPL-3.0）。")
            }
            .accessibilityIdentifier("studioTuningEnabled")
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
                    withAnimation(AppAnimation.quick) { advancedExpanded.toggle() }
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
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("studioTuningAdvanced")
                .accessibilityValue(advancedExpanded ? "已展开" : "已收起")
            }
        } header: {
            Text("音效")
        } footer: {
            if controller.enabled {
                Text(controller.preset.summary)
            }
        }

        if controller.enabled && advancedExpanded {
            Section {
                ForEach(Array(AudioEffectPreset.bandLabels.enumerated()), id: \.offset) { index, label in
                    slider("\(label) Hz", value: eqBinding(index), in: -12...12, step: 0.5) {
                        String(format: "%+.1f dB", $0)
                    }
                }
                slider("前级增益", value: floatBinding(\.preampDB), in: -12...6, step: 0.5) {
                    String(format: "%+.1f dB", $0)
                }
                Button("EQ 归零") {
                    controller.editCustom { $0.eqGains = [Float](repeating: 0, count: 10); $0.preampDB = 0 }
                }
            } header: {
                Text("均衡器")
            } footer: {
                Text("手动调整任意参数后自动切到「自定义」预设，设置会保留。")
            }

            Section {
                Picker("混响", selection: reverbBinding) {
                    ForEach(AudioReverbKind.allCases) { Text($0.rawValue).tag($0) }
                }
                if controller.preset.reverbKind != .off {
                    slider("混响混合", value: floatBinding(\.reverbWetMix), in: 0...100, step: 1) {
                        "\(Int($0))%"
                    }
                }
                Picker("空间模式", selection: spatialBinding) {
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
            } header: {
                Text("空间与混响")
            }

            Section {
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
                Picker("动态", selection: dynamicsBinding) {
                    ForEach(DynamicsMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Button("恢复默认设置", role: .destructive) { controller.resetCustom() }
            } header: {
                Text("音色")
            } footer: {
                Text(controller.preset.dynamicsMode.subtitle)
            }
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
                set: { value in controller.editCustom { $0.reverbKind = value } })
    }

    private var spatialBinding: Binding<AudioSpatialMode> {
        Binding(get: { controller.preset.spatialMode },
                set: { value in controller.editCustom { $0.spatialMode = value } })
    }

    private var dynamicsBinding: Binding<DynamicsMode> {
        Binding(get: { controller.preset.dynamicsMode },
                set: { value in controller.editCustom { $0.dynamicsMode = value } })
    }

    // MARK: - 与 AutoMixSettingsSection 相同的行样式

    private func caption(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text(title)
            Text(detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, format: @escaping (Double) -> String) -> some View {
        StudioSliderRow(title: title, value: value, range: range, step: step, format: format)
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
            // Collapsing the section mid-drag must not lose the adjustment.
            if let draft { value.wrappedValue = draft }
            draft = nil
        }
    }
}
