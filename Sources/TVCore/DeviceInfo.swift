import Foundation

/// What this install and device are, for the account sign-in and the version some sources are told.
public enum DeviceInfo {
    /// A random ID for this install, kept between launches. The defaults key predates this type
    /// (error reports and feedback carried the same ID), so an existing install keeps its ID.
    public static var install: String {
        if let id = UserDefaults.standard.string(forKey: "errorReportsInstall") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "errorReportsInstall")
        return id
    }

    public static func bundleValue(_ key: String) -> String { Bundle.main.infoDictionary?[key] as? String ?? "0" }

    public static var platform: String {
        #if os(tvOS)
        "tvos"
        #elseif os(iOS)
        "ios"
        #else
        "macos"
        #endif
    }

    /// The hardware model ("AppleTV14,1", "iPhone16,2", "Mac15,6"): playback and memory behaviour
    /// often depend on it. Simulators report the model they simulate.
    public static var model: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        #if os(macOS)
        let name = "hw.model"
        #else
        let name = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "-" }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return "-" }
        return String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
    }
}
