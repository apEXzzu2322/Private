import SwiftUI

struct SleepTimerMenu: View {
    private let player: PlayerService
    @ObservedObject private var sleepTimer: SleepTimer

    init(player: PlayerService) {
        self.player = player
        _sleepTimer = ObservedObject(wrappedValue: player.sleepTimer)
    }

    var body: some View {
        Menu {
            if let activeStatus {
                Label(activeStatus, systemImage: "timer")
                    .disabled(true)
                Divider()
            }

            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                Button(String(localized: "\(minutes) 分钟")) {
                    sleepTimer.schedule(afterMinutes: minutes)
                }
                .disabled(!player.hasCurrentTrack)
            }

            Button {
                sleepTimer.scheduleAtEndOfCurrentTrack()
            } label: {
                Label("当前歌曲结束时停止", systemImage: "music.note")
            }
            .disabled(!player.hasCurrentTrack)

            if sleepTimer.state.isActive {
                Divider()
                Button("取消睡眠定时", role: .destructive) {
                    sleepTimer.cancel()
                }
            }
        } label: {
            Label(menuTitle, systemImage: sleepTimer.state.isActive ? "timer.circle.fill" : "timer")
        }
        .disabled(!player.hasCurrentTrack && !sleepTimer.state.isActive)
    }

    private var menuTitle: String {
        switch sleepTimer.state {
        case .inactive:
            return String(localized: "睡眠定时")
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "睡眠定时（剩余 %@）"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "睡眠定时（本曲结束）")
        }
    }

    private var activeStatus: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "剩余 %@"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "将在当前歌曲结束时停止")
        }
    }

    private var remainingDuration: String {
        guard case .countdown(let deadline) = sleepTimer.state else { return "" }
        return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
    }
}

#if os(iOS)
/// 睡眠定时 expanding in place inside the custom … menu capsule,
/// with the same choices and actions as `SleepTimerMenu`.
struct SleepTimerInlineSection: View {
    private let player: PlayerService
    @ObservedObject private var sleepTimer: SleepTimer
    let expanded: Bool
    let onToggle: () -> Void
    let onDismiss: () -> Void

    init(player: PlayerService, expanded: Bool,
         onToggle: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.player = player
        _sleepTimer = ObservedObject(wrappedValue: player.sleepTimer)
        self.expanded = expanded
        self.onToggle = onToggle
        self.onDismiss = onDismiss
    }

    var body: some View {
        InlineMoreMenuRow(
            title: menuTitle,
            systemImage: sleepTimer.state.isActive ? "timer.circle.fill" : "timer",
            chevron: true, expanded: expanded,
            isDisabled: !player.hasCurrentTrack && !sleepTimer.state.isActive,
            action: onToggle)
        if expanded {
            if let activeStatus {
                Text(activeStatus)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 54)
                    .padding(.vertical, 6)
            }
            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                InlineMoreMenuRow(
                    title: String(localized: "\(minutes) 分钟"),
                    indent: 38,
                    isDisabled: !player.hasCurrentTrack) {
                    sleepTimer.schedule(afterMinutes: minutes)
                    onDismiss()
                }
            }
            InlineMoreMenuRow(title: String(localized: "当前歌曲结束时停止"),
                              systemImage: "music.note",
                              indent: 4,
                              isDisabled: !player.hasCurrentTrack) {
                sleepTimer.scheduleAtEndOfCurrentTrack()
                onDismiss()
            }
            if sleepTimer.state.isActive {
                InlineMoreMenuRow(title: String(localized: "取消睡眠定时"),
                                  destructive: true, indent: 38) {
                    sleepTimer.cancel()
                    onDismiss()
                }
            }
        }
    }

    private var menuTitle: String {
        switch sleepTimer.state {
        case .inactive:
            return String(localized: "睡眠定时")
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "睡眠定时（剩余 %@）"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "睡眠定时（本曲结束）")
        }
    }

    private var activeStatus: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "剩余 %@"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "将在当前歌曲结束时停止")
        }
    }

    private var remainingDuration: String {
        guard case .countdown(let deadline) = sleepTimer.state else { return "" }
        return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
    }
}
#endif
