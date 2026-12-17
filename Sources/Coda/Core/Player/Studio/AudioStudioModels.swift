import Foundation

// MARK: - Professional Audio Effects Models

enum AudioEffectCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleMaster = "苹果精调"
    case enhancement = "音质增强"
    case spatial = "空间环绕"
    case environment = "声学环境"
    case genre = "曲风专属"
    case custom = "我的预设"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .appleMaster: return "sparkles"
        case .enhancement: return "waveform.badge.plus"
        case .spatial: return "dot.radiowaves.left.and.right"
        case .environment: return "building.columns"
        case .genre: return "guitars"
        case .custom: return "slider.horizontal.3"
        }
    }
}

enum AudioSpatialMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "关闭"
    case wideStage = "宽广声场"
    case surround3D = "3D 环绕"
    case orbital8D = "8D 环绕"
    case cinemaWide = "影院全景"

    var id: String { rawValue }
}

enum AudioReverbKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "关闭"
    case studio = "录音室"
    case jazzClub = "爵士现场"
    case concertHall = "音乐厅"
    case liveArena = "演唱会"
    case cinema = "影院"
    case cathedral = "大教堂"

    var id: String { rawValue }
}

enum DeviceOptimizationProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "原声默认"
    case iPhoneSpeaker = "iPhone 外放"
    case iPhoneProSpatial = "iPhone 扬声器母带"
    case macSpeaker = "Mac 扬声器"
    case macBookProSixSpeaker = "MacBook Pro 六扬声器"
    case airPods = "AirPods 系列"
    case airPodsProHarman = "AirPods Pro 哈曼校准"
    case airPodsMaxStudio = "AirPods Max 旗舰参考"
    case studioHeadphones = "头戴监听耳机"
    case bluetoothSpeaker = "蓝牙音箱 / 车载"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .none: return "不做设备频响补偿"
        case .iPhoneSpeaker: return "减少刺耳中高频，增强虚拟低频质感"
        case .iPhoneProSpatial: return "补偿微型单元滚降，心理声学低潜 + 瞬态清晰"
        case .macSpeaker: return "拓宽桌面声场，提升低频厚度"
        case .macBookProSixSpeaker: return "适配六扬声器防共振低音与超宽桌面声场"
        case .airPods: return "人声清透、高频顺滑、低频更有弹性"
        case .airPodsProHarman: return "AutoEq 哈曼 2019 频响校准 + bs2b 脱头声场"
        case .airPodsMaxStudio: return "填补 4kHz 凹陷，还原旗舰母带空气感"
        case .studioHeadphones: return "Bauer bs2b 交叉馈送缓解头中效应，耐听自然"
        case .bluetoothSpeaker: return "低切防浑浊，增强动态与户外清晰度"
        }
    }

    var systemImage: String {
        switch self {
        case .none: return "speaker.wave.2"
        case .iPhoneSpeaker: return "iphone"
        case .iPhoneProSpatial: return "iphone.radiowaves.left.and.right"
        case .macSpeaker: return "laptopcomputer"
        case .macBookProSixSpeaker: return "macbook"
        case .airPods: return "airpodspro"
        case .airPodsProHarman: return "airpodspro"
        case .airPodsMaxStudio: return "airpodsmax"
        case .studioHeadphones: return "headphones"
        case .bluetoothSpeaker: return "hifispeaker"
        }
    }

    /// 10-band EQ compensation offsets in dB (32, 64, 125, 250, 500, 1K, 2K, 4K, 8K, 16K Hz).
    var eqOffsets: [Float] {
        switch self {
        case .none:
            return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .iPhoneSpeaker:
            return [-3.0, 1.5, 3.2, 1.5, -0.5, 0.5, 1.2, -1.5, 1.0, 2.0]
        case .iPhoneProSpatial:
            return [-2.0, 2.2, 3.8, 1.2, -0.6, 0.8, 1.6, -1.2, 2.0, 2.8]
        case .macSpeaker:
            return [1.0, 2.8, 2.0, 0.5, -0.5, 0.0, 0.8, 1.2, 1.5, 1.8]
        case .macBookProSixSpeaker:
            return [2.2, 3.2, 1.4, -0.8, -0.4, 0.4, 1.4, 2.0, 2.6, 2.8]
        case .airPods:
            return [1.8, 2.2, 1.0, -0.5, 0.2, 1.0, 1.5, 1.2, 1.6, 2.0]
        case .airPodsProHarman:
            // AutoEq / Oratory1990 Harman IE 2019 target curve for AirPods Pro 2/3
            return [2.4, 1.8, -0.4, -1.8, -0.5, 0.8, 1.6, 2.4, 3.0, 2.6]
        case .airPodsMaxStudio:
            // AutoEq Harman OE 2018 target compensation for AirPods Max (fills 4kHz dip)
            return [1.2, 0.8, -1.2, -0.8, 0.2, 0.6, 2.0, 3.8, 2.2, 2.5]
        case .studioHeadphones:
            return [0.8, 0.6, 0.2, 0.0, 0.0, 0.2, 0.4, -0.4, 0.3, 0.6]
        case .bluetoothSpeaker:
            return [-2.0, 2.0, 1.5, -1.2, 0.5, 1.2, 1.8, 1.5, 1.2, 1.0]
        }
    }

    var bassPunchBoost: Float {
        switch self {
        case .iPhoneSpeaker: return 0.32
        case .iPhoneProSpatial: return 0.42
        case .macSpeaker: return 0.22
        case .macBookProSixSpeaker: return 0.28
        case .airPods: return 0.14
        case .airPodsProHarman: return 0.16
        case .airPodsMaxStudio: return 0.08
        case .bluetoothSpeaker: return 0.18
        case .none, .studioHeadphones: return 0
        }
    }

    var stereoWidthBoost: Float {
        switch self {
        case .iPhoneProSpatial: return 0.12
        case .macSpeaker: return 0.18
        case .macBookProSixSpeaker: return 0.26
        case .studioHeadphones: return -0.05 // subtle crossfeed feel
        default: return 0
        }
    }

    var headphoneCrossfeed: Float {
        switch self {
        case .studioHeadphones: return 0.22
        case .airPodsMaxStudio: return 0.24
        case .airPodsProHarman: return 0.18
        case .airPods: return 0.12
        default: return 0
        }
    }

    var tubeWarmthBoost: Float {
        switch self {
        case .iPhoneProSpatial: return 0.15
        case .macBookProSixSpeaker: return 0.12
        case .airPodsProHarman: return 0.08
        case .airPodsMaxStudio: return 0.10
        default: return 0
        }
    }

    var transientClarityBoost: Float {
        switch self {
        case .iPhoneProSpatial: return 0.25
        case .macBookProSixSpeaker: return 0.22
        case .airPodsProHarman: return 0.20
        case .airPodsMaxStudio: return 0.18
        default: return 0
        }
    }
}

enum DynamicsMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "关闭"
    case balanced = "智能音量均衡"
    case night = "夜间柔听"
    case punch = "饱满动态"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .off: return "保留原始动态范围"
        case .balanced: return "平稳不同歌曲间音量落差"
        case .night: return "压缩大动态，低音量也清晰"
        case .punch: return "增强鼓点与整体能量感"
        }
    }
}

struct AudioEffectPreset: Codable, Identifiable, Equatable, Sendable {
    static let bandFrequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandLabels: [String] = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    let id: String
    var name: String
    var category: AudioEffectCategory
    var summary: String
    /// 10 bands in dB, clamped to -12...12.
    var eqGains: [Float]
    var preampDB: Float
    var reverbKind: AudioReverbKind
    var reverbWetMix: Float // 0...100
    var spatialMode: AudioSpatialMode
    var spatialDepth: Float // 0...1
    var stereoWidth: Float  // 0...2 (1.0 = natural)
    var bassPunch: Float    // 0...1 harmonic sub-bass enhancement
    var detailExciter: Float // 0...1 high-frequency presence exciter
    var tubeWarmth: Float = 0 // 0...1 asymmetric triode analog warmth
    var transientClarity: Float = 0 // 0...1 mastering transient & M/S air polish
    var dynamicsMode: DynamicsMode
    var isBuiltIn: Bool

    init(
        id: String,
        name: String,
        category: AudioEffectCategory,
        summary: String,
        eqGains: [Float],
        preampDB: Float,
        reverbKind: AudioReverbKind,
        reverbWetMix: Float,
        spatialMode: AudioSpatialMode,
        spatialDepth: Float,
        stereoWidth: Float,
        bassPunch: Float,
        detailExciter: Float,
        tubeWarmth: Float = 0,
        transientClarity: Float = 0,
        dynamicsMode: DynamicsMode,
        isBuiltIn: Bool
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.summary = summary
        self.eqGains = eqGains
        self.preampDB = preampDB
        self.reverbKind = reverbKind
        self.reverbWetMix = reverbWetMix
        self.spatialMode = spatialMode
        self.spatialDepth = spatialDepth
        self.stereoWidth = stereoWidth
        self.bassPunch = bassPunch
        self.detailExciter = detailExciter
        self.tubeWarmth = tubeWarmth
        self.transientClarity = transientClarity
        self.dynamicsMode = dynamicsMode
        self.isBuiltIn = isBuiltIn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        category = try c.decode(AudioEffectCategory.self, forKey: .category)
        summary = try c.decode(String.self, forKey: .summary)
        eqGains = try c.decode([Float].self, forKey: .eqGains)
        preampDB = try c.decode(Float.self, forKey: .preampDB)
        reverbKind = try c.decode(AudioReverbKind.self, forKey: .reverbKind)
        reverbWetMix = try c.decode(Float.self, forKey: .reverbWetMix)
        spatialMode = try c.decode(AudioSpatialMode.self, forKey: .spatialMode)
        spatialDepth = try c.decode(Float.self, forKey: .spatialDepth)
        stereoWidth = try c.decode(Float.self, forKey: .stereoWidth)
        bassPunch = try c.decode(Float.self, forKey: .bassPunch)
        detailExciter = try c.decode(Float.self, forKey: .detailExciter)
        tubeWarmth = try c.decodeIfPresent(Float.self, forKey: .tubeWarmth) ?? 0
        transientClarity = try c.decodeIfPresent(Float.self, forKey: .transientClarity) ?? 0
        dynamicsMode = try c.decode(DynamicsMode.self, forKey: .dynamicsMode)
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
    }

    static let flat = AudioEffectPreset(
        id: "builtin.flat",
        name: "原声直通",
        category: .enhancement,
        summary: "关闭音效处理，零额外开销直通输出",
        eqGains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        preampDB: 0,
        reverbKind: .off,
        reverbWetMix: 0,
        spatialMode: .off,
        spatialDepth: 0,
        stereoWidth: 1.0,
        bassPunch: 0,
        detailExciter: 0,
        tubeWarmth: 0,
        transientClarity: 0,
        dynamicsMode: .off,
        isBuiltIn: true
    )

    var isTransparent: Bool {
        eqGains.allSatisfy { abs($0) < 0.05 }
            && abs(preampDB) < 0.05
            && (reverbKind == .off || reverbWetMix < 0.5)
            && (spatialMode == .off || spatialDepth < 0.01)
            && abs(stereoWidth - 1.0) < 0.01
            && bassPunch < 0.01
            && detailExciter < 0.01
            && tubeWarmth < 0.01
            && transientClarity < 0.01
            && dynamicsMode == .off
    }

    static let builtInPresets: [AudioEffectPreset] = [
        // 0. 苹果精调（针对 iPhone / MacBook / AirPods 旗舰级声学升级）
        AudioEffectPreset(
            id: "builtin.apple_digital_master",
            name: "苹果母带 Hi-Fi",
            category: .appleMaster,
            summary: "母带瞬态解析 + 胆机微谐波 + M/S 空气声场，全频段通透越级",
            eqGains: [1.8, 2.0, 0.8, -0.8, 0.0, 0.8, 1.8, 2.5, 3.0, 3.2],
            preampDB: -1.6,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.30,
            stereoWidth: 1.18, bassPunch: 0.22, detailExciter: 0.24,
            tubeWarmth: 0.22, transientClarity: 0.42,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.harman_2019",
            name: "哈曼 2019 旗舰参考",
            category: .appleMaster,
            summary: "基于 AutoEq 哈曼目标声学曲线，三频均衡耐听、结像精准",
            eqGains: [2.6, 2.2, 0.4, -1.5, -0.4, 0.6, 1.8, 2.6, 3.0, 2.4],
            preampDB: -1.8,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.22,
            stereoWidth: 1.12, bassPunch: 0.22, detailExciter: 0.26,
            tubeWarmth: 0.12, transientClarity: 0.35,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.iphone_speaker_master",
            name: "iPhone 外放越级增强",
            category: .appleMaster,
            summary: "心理声学虚拟低潜 + 抑刺耳中高频，让手机小扬声器听出饱满厚度",
            eqGains: [-1.5, 2.6, 4.0, 1.5, -0.5, 0.8, 1.8, -1.0, 2.2, 2.8],
            preampDB: -2.0,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.32,
            stereoWidth: 1.24, bassPunch: 0.58, detailExciter: 0.22,
            tubeWarmth: 0.26, transientClarity: 0.40,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.macbook_desktop_stage",
            name: "MacBook 澎湃桌面声场",
            category: .appleMaster,
            summary: "释放 Mac 立体声扬声器超宽横向声场与弹性低频，桌面听歌临场感拉满",
            eqGains: [2.5, 3.5, 1.8, -0.8, -0.4, 0.5, 1.6, 2.4, 3.0, 3.2],
            preampDB: -2.0,
            reverbKind: .studio, reverbWetMix: 8,
            spatialMode: .wideStage, spatialDepth: 0.48,
            stereoWidth: 1.44, bassPunch: 0.36, detailExciter: 0.28,
            tubeWarmth: 0.18, transientClarity: 0.36,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.airpods_spatial_master",
            name: "AirPods 空间母带",
            category: .appleMaster,
            summary: "脱头环绕定位 + 哈曼耳道补偿 + 细腻空气感，耳机党质感飙升",
            eqGains: [2.4, 2.2, 0.6, -1.4, 0.0, 1.0, 2.2, 3.0, 3.4, 3.0],
            preampDB: -2.0,
            reverbKind: .studio, reverbWetMix: 10,
            spatialMode: .surround3D, spatialDepth: 0.52,
            stereoWidth: 1.32, bassPunch: 0.24, detailExciter: 0.30,
            tubeWarmth: 0.20, transientClarity: 0.44,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.tube_vinyl_master",
            name: "纯正黑胶胆机母带",
            category: .appleMaster,
            summary: "偶次电子管模拟饱和 + 温润中低频密度，丝滑久听不累",
            eqGains: [2.4, 3.2, 2.4, 1.5, 0.8, 0.6, 0.2, -0.8, -1.2, -1.6],
            preampDB: -1.8,
            reverbKind: .studio, reverbWetMix: 10,
            spatialMode: .wideStage, spatialDepth: 0.18,
            stereoWidth: 1.10, bassPunch: 0.32, detailExciter: 0.08,
            tubeWarmth: 0.68, transientClarity: 0.18,
            dynamicsMode: .balanced, isBuiltIn: true
        ),

        // 1. 音质增强
        .flat,
        AudioEffectPreset(
            id: "builtin.vocal_clarity",
            name: "清澈人声",
            category: .enhancement,
            summary: "突出 1K–4K 人声核心频段，削减浑浊低中频",
            eqGains: [-1.5, -1.0, -1.0, -1.5, 0.5, 2.5, 4.0, 3.8, 2.0, 1.0],
            preampDB: -1.5,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 0.96, bassPunch: 0, detailExciter: 0.25,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.deep_bass",
            name: "澎湃重低音",
            category: .enhancement,
            summary: "深潜超低频 + 谐波低音激励，防爆音不糊人声",
            eqGains: [6.5, 5.8, 3.8, 1.2, -0.5, -0.5, 0.5, 1.2, 1.8, 1.5],
            preampDB: -3.0,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.2,
            stereoWidth: 1.08, bassPunch: 0.55, detailExciter: 0.12,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.airy_treble",
            name: "晶莹高音",
            category: .enhancement,
            summary: "增强高频空气感与器乐泛音，通透不刺耳",
            eqGains: [0.0, 0.0, -0.5, -0.5, 0.0, 0.8, 2.0, 3.8, 5.2, 5.8],
            preampDB: -2.0,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.25,
            stereoWidth: 1.12, bassPunch: 0, detailExciter: 0.45,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.hifi_detail",
            name: "Hi-Fi 细节解析",
            category: .enhancement,
            summary: "高解析微调曲线，还原器乐分离度与瞬态细节",
            eqGains: [1.5, 1.8, 0.8, -0.8, 0.2, 0.8, 1.8, 2.6, 3.2, 3.5],
            preampDB: -1.5,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.28,
            stereoWidth: 1.15, bassPunch: 0.15, detailExciter: 0.35,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.warm_analog",
            name: "温暖胆机",
            category: .enhancement,
            summary: "醇厚中低频与柔顺高频，模拟黑胶/电子管听感",
            eqGains: [2.0, 3.0, 2.5, 1.8, 1.0, 0.5, -0.5, -1.2, -1.8, -2.2],
            preampDB: -1.5,
            reverbKind: .studio, reverbWetMix: 8,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1.04, bassPunch: 0.28, detailExciter: 0,
            tubeWarmth: 0.48, transientClarity: 0.12,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.night_loudness",
            name: "深夜等响度细节增强",
            category: .enhancement,
            summary: "Fletcher-Munson 等响度补偿，15% 小音量下也能听清饱满低频与人声细节",
            eqGains: [3.6, 3.0, 1.4, 0.0, -0.4, 0.6, 1.5, 2.0, 2.6, 2.2],
            preampDB: -1.8,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.16,
            stereoWidth: 1.08, bassPunch: 0.26, detailExciter: 0.18,
            tubeWarmth: 0.26, transientClarity: 0.30,
            dynamicsMode: .night, isBuiltIn: true
        ),

        // 2. 空间环绕
        AudioEffectPreset(
            id: "builtin.wide_stage",
            name: "宽广声场",
            category: .spatial,
            summary: "M/S 立体声场扩展，器乐横向定位更开阔",
            eqGains: [1.0, 1.2, 0.5, -0.5, 0.0, 0.5, 1.5, 2.0, 2.5, 2.2],
            preampDB: -1.5,
            reverbKind: .studio, reverbWetMix: 10,
            spatialMode: .wideStage, spatialDepth: 0.55,
            stereoWidth: 1.48, bassPunch: 0.12, detailExciter: 0.2,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.surround_3d",
            name: "3D 空间环绕",
            category: .spatial,
            summary: "双耳时差微延迟 + 立体声环绕包覆感",
            eqGains: [2.2, 2.5, 1.2, -0.8, 0.0, 0.8, 2.0, 2.5, 3.0, 2.6],
            preampDB: -2.0,
            reverbKind: .concertHall, reverbWetMix: 18,
            spatialMode: .surround3D, spatialDepth: 0.65,
            stereoWidth: 1.42, bassPunch: 0.2, detailExciter: 0.22,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.orbital_8d",
            name: "8D 环绕漫游",
            category: .spatial,
            summary: "声像围绕头部平滑旋转，配合耳机体验最佳",
            eqGains: [2.0, 2.2, 1.0, -0.5, 0.0, 0.6, 1.8, 2.2, 2.8, 2.4],
            preampDB: -2.0,
            reverbKind: .concertHall, reverbWetMix: 22,
            spatialMode: .orbital8D, spatialDepth: 0.85,
            stereoWidth: 1.35, bassPunch: 0.18, detailExciter: 0.2,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.cinema_spatial",
            name: "影院全景声",
            category: .spatial,
            summary: "宽银幕环绕纵深与强劲低频下潜，适合 OST 与大片原声",
            eqGains: [4.5, 4.0, 2.0, -0.5, 0.2, 1.5, 2.2, 2.0, 2.5, 2.0],
            preampDB: -2.5,
            reverbKind: .cinema, reverbWetMix: 24,
            spatialMode: .cinemaWide, spatialDepth: 0.72,
            stereoWidth: 1.55, bassPunch: 0.35, detailExciter: 0.18,
            dynamicsMode: .punch, isBuiltIn: true
        ),

        // 3. 声学环境
        AudioEffectPreset(
            id: "builtin.env_hall",
            name: "维也纳音乐厅",
            category: .environment,
            summary: "自然优雅的大厅堂残响，适合交响与抒情现场",
            eqGains: [1.5, 1.2, 0.5, 0.0, 0.2, 0.8, 1.5, 2.2, 2.8, 2.2],
            preampDB: -1.5,
            reverbKind: .concertHall, reverbWetMix: 30,
            spatialMode: .wideStage, spatialDepth: 0.4,
            stereoWidth: 1.28, bassPunch: 0.1, detailExciter: 0.15,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.env_studio",
            name: "专业录音棚",
            category: .environment,
            summary: "紧致干爽的近场监听反射，突出人声与乐器质感",
            eqGains: [0.5, 0.8, 0.2, -0.5, 0.5, 1.2, 1.8, 1.5, 1.2, 1.0],
            preampDB: -1.0,
            reverbKind: .studio, reverbWetMix: 14,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1.05, bassPunch: 0.08, detailExciter: 0.18,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.env_live",
            name: "Live 演唱会",
            category: .environment,
            summary: "宏大体育馆空间临场感，鼓点与人声充满张力",
            eqGains: [3.2, 3.0, 1.5, -0.8, 0.5, 1.8, 2.8, 3.2, 2.8, 2.0],
            preampDB: -2.2,
            reverbKind: .liveArena, reverbWetMix: 34,
            spatialMode: .surround3D, spatialDepth: 0.5,
            stereoWidth: 1.38, bassPunch: 0.28, detailExciter: 0.25,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.env_jazz_club",
            name: "爵士小酒馆",
            category: .environment,
            summary: "木质亲密小空间混响，低音贝斯温暖、铜管顺滑",
            eqGains: [1.8, 2.4, 1.5, 0.8, -0.5, 0.6, 1.4, 1.8, 1.2, 0.5],
            preampDB: -1.2,
            reverbKind: .jazzClub, reverbWetMix: 22,
            spatialMode: .wideStage, spatialDepth: 0.25,
            stereoWidth: 1.14, bassPunch: 0.15, detailExciter: 0.1,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.env_cathedral",
            name: "空灵大教堂",
            category: .environment,
            summary: "绵长圣洁的厅堂长混响，适合合唱与纯音乐",
            eqGains: [0.5, 0.5, 0.0, -0.5, 0.2, 1.0, 1.8, 2.5, 3.0, 2.5],
            preampDB: -1.8,
            reverbKind: .cathedral, reverbWetMix: 42,
            spatialMode: .wideStage, spatialDepth: 0.5,
            stereoWidth: 1.35, bassPunch: 0, detailExciter: 0.2,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.livehouse_intimate",
            name: "LiveHouse 零距离现场",
            category: .environment,
            summary: "近场鼓点瞬态冲击 + 温暖舞台模拟染色，仿佛站在第一排听乐队演现场",
            eqGains: [3.2, 3.0, 1.6, -0.8, 0.2, 1.4, 2.4, 2.8, 2.4, 1.8],
            preampDB: -2.2,
            reverbKind: .jazzClub, reverbWetMix: 20,
            spatialMode: .surround3D, spatialDepth: 0.42,
            stereoWidth: 1.30, bassPunch: 0.38, detailExciter: 0.22,
            tubeWarmth: 0.30, transientClarity: 0.52,
            dynamicsMode: .punch, isBuiltIn: true
        ),

        // 4. 曲风专属
        AudioEffectPreset(
            id: "builtin.genre_pop",
            name: "流行 Pop",
            category: .genre,
            summary: "微微笑曲线，节奏明快、人声贴耳耐听",
            eqGains: [1.5, 2.5, 1.8, 0.0, -0.8, 0.5, 2.0, 2.8, 2.2, 1.5],
            preampDB: -1.5,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.15,
            stereoWidth: 1.08, bassPunch: 0.18, detailExciter: 0.18,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_rock",
            name: "摇滚 Rock",
            category: .genre,
            summary: "强化电吉他中高频冲劲与底鼓弹性",
            eqGains: [4.0, 3.2, 1.5, -1.0, -1.5, 0.8, 2.8, 4.0, 3.5, 2.5],
            preampDB: -2.2,
            reverbKind: .studio, reverbWetMix: 10,
            spatialMode: .wideStage, spatialDepth: 0.22,
            stereoWidth: 1.18, bassPunch: 0.26, detailExciter: 0.28,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_edm",
            name: "电子 EDM",
            category: .genre,
            summary: "强力 Sub-Bass 下潜 + 合成器高频亮度与超宽声场",
            eqGains: [5.5, 5.0, 2.5, -1.2, -1.0, 0.5, 2.0, 3.5, 4.5, 4.0],
            preampDB: -2.8,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .wideStage, spatialDepth: 0.45,
            stereoWidth: 1.32, bassPunch: 0.45, detailExciter: 0.32,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_folk",
            name: "民谣 Acoustic",
            category: .genre,
            summary: "突出木吉他拨弦质感与自然人声呼吸感",
            eqGains: [-0.5, 0.8, 1.5, 0.5, 0.8, 1.8, 2.5, 3.0, 2.5, 1.8],
            preampDB: -1.2,
            reverbKind: .studio, reverbWetMix: 12,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1.06, bassPunch: 0, detailExciter: 0.22,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_classical",
            name: "古典 Classical",
            category: .genre,
            summary: "保留完整自然动态，弦乐丝滑、声场层次分明",
            eqGains: [1.5, 1.2, 0.5, 0.2, 0.0, 0.2, 1.0, 2.0, 2.8, 3.0],
            preampDB: -1.2,
            reverbKind: .concertHall, reverbWetMix: 18,
            spatialMode: .wideStage, spatialDepth: 0.3,
            stereoWidth: 1.22, bassPunch: 0, detailExciter: 0.15,
            dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_hiphop",
            name: "说唱 Hip-Hop",
            category: .genre,
            summary: "808 鼓点扎实有力，同时保持人声咬字清晰",
            eqGains: [5.0, 4.8, 2.8, 0.5, -1.0, 1.0, 2.4, 2.2, 1.8, 2.0],
            preampDB: -2.5,
            reverbKind: .off, reverbWetMix: 0,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1.06, bassPunch: 0.42, detailExciter: 0.18,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_acg",
            name: "ACG / 日系女声",
            category: .genre,
            summary: "清亮甜美女声与清脆高频乐器，不闷不刺",
            eqGains: [1.0, 1.5, 0.5, -1.0, 0.5, 1.8, 3.2, 3.5, 3.8, 3.2],
            preampDB: -1.8,
            reverbKind: .studio, reverbWetMix: 8,
            spatialMode: .wideStage, spatialDepth: 0.2,
            stereoWidth: 1.12, bassPunch: 0.1, detailExciter: 0.3,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.genre_sleep",
            name: "轻音乐 / 夜间助眠",
            category: .genre,
            summary: "柔化尖锐高频并压缩突发动态，轻柔舒缓",
            eqGains: [0.5, 1.0, 1.0, 0.8, 0.5, 0.0, -1.2, -2.5, -3.5, -4.0],
            preampDB: -1.0,
            reverbKind: .studio, reverbWetMix: 12,
            spatialMode: .off, spatialDepth: 0,
            stereoWidth: 0.94, bassPunch: 0, detailExciter: 0,
            dynamicsMode: .night, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.studio_dialogue", name: "近场人声", category: .genre,
            summary: "削减低中频遮蔽，突出咬字，保留原始空间",
            eqGains: [-2.2, -1.1, -0.8, -1.7, -0.8, 0.6, 1.7, 1.0, -0.3, 0.5],
            preampDB: -2.1, reverbKind: .off, reverbWetMix: 0, spatialMode: .off, spatialDepth: 0,
            stereoWidth: 0.96, bassPunch: 0, detailExciter: 0.07, dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.studio_nightdrive", name: "夜航座舱", category: .genre,
            summary: "收紧轰鸣低频，保持中频稳定，适合低音量车载播放",
            eqGains: [-2.8, -1.2, -0.8, -0.6, 0, 1.0, 1.6, 0.3, -0.8, -1.1],
            preampDB: -4.2, reverbKind: .off, reverbWetMix: 0, spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1, bassPunch: 0.05, detailExciter: 0, dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.studio_chamber", name: "木质小厅", category: .genre,
            summary: "为原声乐器增添轻微早反射与通透感",
            eqGains: [-1.5, -0.5, 0.7, 0.3, -0.9, 0.1, 0.9, 0.4, 1.2, 1.0],
            preampDB: -2.5, reverbKind: .jazzClub, reverbWetMix: 6, spatialMode: .wideStage, spatialDepth: 0.14,
            stereoWidth: 1.08, bassPunch: 0, detailExciter: 0.08, dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.airpods_master", name: "AirPods Pro 母带", category: .appleMaster,
            summary: "针对入耳动圈优化 45Hz 下潜与清晰临场，自然交叉馈送",
            eqGains: [2.4, 1.4, -0.4, -0.8, 0.2, 0.8, 1.8, 2.2, 1.4, 1.8],
            preampDB: -2.4, reverbKind: .off, reverbWetMix: 0, spatialMode: .wideStage, spatialDepth: 0.22,
            stereoWidth: 1.08, bassPunch: 0.18, detailExciter: 0.20, dynamicsMode: .off, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.tube_warmth", name: "胆机真空管暖声", category: .enhancement,
            summary: "模拟电子管偶次谐波润泽，人声醇厚顺滑极耐听",
            eqGains: [1.8, 2.2, 1.5, 0.6, 0.2, 0.4, -0.4, -0.8, 0.6, -0.6],
            preampDB: -2.0, reverbKind: .off, reverbWetMix: 0, spatialMode: .off, spatialDepth: 0,
            stereoWidth: 1.04, bassPunch: 0.14, detailExciter: 0.08, tubeWarmth: 0.42, transientClarity: 0.05,
            dynamicsMode: .balanced, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.livehouse_punch", name: "Livehouse 现场冲击", category: .environment,
            summary: "紧凑弹性鼓点冲击配合小舞台空间声场，现场张力十足",
            eqGains: [3.2, 2.4, 0.6, -0.8, 0.2, 1.2, 1.8, 1.4, 2.0, 1.6],
            preampDB: -3.2, reverbKind: .jazzClub, reverbWetMix: 12, spatialMode: .wideStage, spatialDepth: 0.34,
            stereoWidth: 1.18, bassPunch: 0.36, detailExciter: 0.24, transientClarity: 0.28,
            dynamicsMode: .punch, isBuiltIn: true
        ),
        AudioEffectPreset(
            id: "builtin.midnight_lullaby", name: "深夜轻眠柔音", category: .enhancement,
            summary: "柔和动态平衡与齿音柔化，夜间低音量听歌清晰不刺耳",
            eqGains: [1.6, 1.4, 0.6, 0.2, 0.0, -0.6, -1.6, -2.6, -2.2, -1.8],
            preampDB: -1.5, reverbKind: .off, reverbWetMix: 0, spatialMode: .off, spatialDepth: 0,
            stereoWidth: 0.96, bassPunch: 0.10, detailExciter: 0.0, tubeWarmth: 0.18, transientClarity: 0.0,
            dynamicsMode: .night, isBuiltIn: true
        ),
    ]
}

// MARK: - Professional Playback Tuning Models

struct ProTuningSettings: Codable, Equatable, Sendable {
    /// Pitch shift in semitones (-12...+12).
    var semitones: Int = 0
    /// Fine pitch adjustment in cents (-50...+50).
    var cents: Double = 0
    /// Stepless speed compensation linked to pitch shift (0.0 = pure time-independent pitch shift,
    /// 1.0 = full natural tape/vinyl varispeed `2^(pitchCents/1200)` with zero phase-vocoder artifacts;
    /// any intermediate value blends `AVAudioUnitVarispeed` with residual `AVAudioUnitTimePitch`).
    var pitchSpeedCompensation: Double = 0.0
    /// Playback speed multiplier (0.50...2.00). Preserves pitch independently.
    var speed: Double = 1.0
    /// Vocal timbre / formant shift (-6.0...+6.0).
    var formantShift: Double = 0.0
    /// Left/Right stereo balance (-1.0 full left ... 0.0 center ... +1.0 full right).
    var balance: Double = 0.0
    /// Stereo width override multiplier (0.0 mono ... 1.0 normal ... 2.0 ultra wide).
    var stereoWidth: Double = 1.0
    /// Optional real-time DSP center-vocal suppression (0.0 off ... 1.0 max).
    /// Clearly distinguished from real online/AI accompaniment.
    var dspVocalSuppression: Double = 0.0
    /// AB Loop practice points.
    var abLoopEnabled: Bool = false
    var abLoopStart: TimeInterval? = nil
    var abLoopEnd: TimeInterval? = nil

    static let `default` = ProTuningSettings()

    init(
        semitones: Int = 0,
        cents: Double = 0,
        pitchSpeedCompensation: Double = 0.0,
        speed: Double = 1.0,
        formantShift: Double = 0.0,
        balance: Double = 0.0,
        stereoWidth: Double = 1.0,
        dspVocalSuppression: Double = 0.0,
        abLoopEnabled: Bool = false,
        abLoopStart: TimeInterval? = nil,
        abLoopEnd: TimeInterval? = nil
    ) {
        self.semitones = semitones
        self.cents = cents
        self.pitchSpeedCompensation = pitchSpeedCompensation
        self.speed = speed
        self.formantShift = formantShift
        self.balance = balance
        self.stereoWidth = stereoWidth
        self.dspVocalSuppression = dspVocalSuppression
        self.abLoopEnabled = abLoopEnabled
        self.abLoopStart = abLoopStart
        self.abLoopEnd = abLoopEnd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        semitones = try c.decodeIfPresent(Int.self, forKey: .semitones) ?? 0
        cents = try c.decodeIfPresent(Double.self, forKey: .cents) ?? 0
        pitchSpeedCompensation = try c.decodeIfPresent(Double.self, forKey: .pitchSpeedCompensation) ?? 0.0
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1.0
        formantShift = try c.decodeIfPresent(Double.self, forKey: .formantShift) ?? 0.0
        balance = try c.decodeIfPresent(Double.self, forKey: .balance) ?? 0.0
        stereoWidth = try c.decodeIfPresent(Double.self, forKey: .stereoWidth) ?? 1.0
        dspVocalSuppression = try c.decodeIfPresent(Double.self, forKey: .dspVocalSuppression) ?? 0.0
        abLoopEnabled = try c.decodeIfPresent(Bool.self, forKey: .abLoopEnabled) ?? false
        abLoopStart = try c.decodeIfPresent(TimeInterval.self, forKey: .abLoopStart)
        abLoopEnd = try c.decodeIfPresent(TimeInterval.self, forKey: .abLoopEnd)
    }

    var totalPitchCents: Float {
        Float(min(max(Double(semitones) * 100.0 + cents, -1250.0), 1250.0))
    }

    var clampedSpeed: Float {
        Float(min(max(speed, 0.5), 2.0))
    }

    var clampedPitchSpeedCompensation: Double {
        min(max(pitchSpeedCompensation, 0.0), 1.0)
    }

    /// Natural polyphase-sinc varispeed multiplier carrying `clampedPitchSpeedCompensation`
    /// fraction of the requested pitch shift with zero phase-vocoder artifacts.
    var varispeedRate: Float {
        let total = Double(totalPitchCents)
        let comp = clampedPitchSpeedCompensation
        guard abs(total) >= 0.1, comp >= 0.001 else { return 1.0 }
        let ratio = pow(2.0, (total * comp) / 1200.0)
        return Float(min(max(ratio, 0.5), 2.0))
    }

    /// Remaining pitch shift (in cents) handled by high-overlap `AVAudioUnitTimePitch`
    /// after subtracting the exact musical pitch already achieved by `varispeedRate`.
    /// Reaches exact 0.0 at 100% compensation so `TimePitch` is cleanly bypassed.
    var residualPitchCents: Float {
        let total = Double(totalPitchCents)
        guard abs(total) >= 0.1 else { return 0.0 }
        let achievedByVarispeed = 1200.0 * log2(Double(varispeedRate))
        let residual = total - achievedByVarispeed
        return abs(residual) < 0.2 ? 0.0 : Float(residual)
    }

    /// Combined true audible playback rate (independent speed × varispeed pitch compensation)
    /// used by lyrics sync, Folia stage extrapolation, NowPlaying, and live BPM readout.
    var effectivePlaybackRate: Float {
        Float(min(max(Double(clampedSpeed) * Double(varispeedRate), 0.25), 4.0))
    }

    var isTimePitchUnity: Bool {
        semitones == 0 && abs(cents) < 0.1 && abs(speed - 1.0) < 0.001 && abs(varispeedRate - 1.0) < 0.001
    }

    var isDSPDefault: Bool {
        abs(formantShift) < 0.05
            && abs(balance) < 0.01
            && abs(stereoWidth - 1.0) < 0.01
            && dspVocalSuppression < 0.01
    }

    var isDefault: Bool {
        isTimePitchUnity && isDSPDefault && pitchSpeedCompensation < 0.005 && !abLoopEnabled && abLoopStart == nil && abLoopEnd == nil
    }

    var hasActiveAudioModification: Bool {
        !isTimePitchUnity || !isDSPDefault
    }

    var pitchSummary: String {
        if semitones == 0 && abs(cents) < 0.5 { return "原调" }
        var parts: [String] = []
        if semitones != 0 {
            parts.append(semitones > 0 ? "+\(semitones) 半音" : "\(semitones) 半音")
        }
        if abs(cents) >= 0.5 {
            let rounded = Int(cents.rounded())
            parts.append(rounded > 0 ? "+\(rounded) 音分" : "\(rounded) 音分")
        }
        if clampedPitchSpeedCompensation >= 0.01 {
            parts.append(String(format: "· %.2fx", varispeedRate))
        }
        return parts.joined(separator: " ")
    }
}

struct ProTuningPreset: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var settings: ProTuningSettings
}

struct TrackTheoryInfo: Codable, Equatable, Sendable {
    let bpm: Double
    let keyName: String?
    let confidence: Double

    var formattedBPM: String {
        bpm > 0 ? "\(Int(bpm.rounded())) BPM" : "—"
    }
}

enum MetronomeTimeSignature: String, Codable, CaseIterable, Identifiable, Sendable {
    case twoFour = "2/4"
    case threeFour = "3/4"
    case fourFour = "4/4"
    case sixEight = "6/8"

    var id: String { rawValue }

    var beatsPerBar: Int {
        switch self {
        case .twoFour: return 2
        case .threeFour: return 3
        case .fourFour: return 4
        case .sixEight: return 6
        }
    }
}
