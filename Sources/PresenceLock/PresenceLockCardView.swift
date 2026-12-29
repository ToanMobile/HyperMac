// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — PresenceLock Card View (Shortcuts Tab)

import SwiftUI

public struct PresenceLockCardView: View {
    @ObservedObject var manager: PresenceLockManager
    @ObservedObject var permissionsManager: PermissionsManager

    private let intervalPresets: [Int] = [5, 10, 30, 60]

    @MainActor
    public init(
        manager: PresenceLockManager? = nil,
        permissionsManager: PermissionsManager? = nil
    ) {
        self.manager = manager ?? .shared
        self.permissionsManager = permissionsManager ?? .shared
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header Row
            HStack(spacing: 8) {
                Image(systemName: headerIconName)
                    .font(.system(size: FS.title))
                    .foregroundStyle(headerIconColor)

                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("Tự khóa màn hình (Camera)", "Auto-Lock by Camera"))
                        .font(.system(size: FS.label, weight: .semibold))
                        .lineLimit(1)

                    Text(subtitleText)
                        .font(.system(size: FS.caption))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        manager.isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: manager.isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: FS.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding<Bool>(
                    get: { manager.isFeatureEnabled },
                    set: { manager.setFeatureEnabled($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }

            // One-time confirmation banner when an SMAppService-only standalone PresenceLock.app exists
            // and HyperMac's Launch at Login is off (avoids silently guessing or silently losing startup).
            if manager.needsLaunchAtLoginConfirmation && !manager.isBlockedByRunningStandalone && !manager.isMigratingLegacy {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: FS.caption, weight: .semibold))
                            .foregroundStyle(Tone.warn)
                        Text(tr("Bản PresenceLock cũ có thể đang tự bật khi khởi động máy. Bật Khởi động cùng macOS cho HyperMac rồi dọn bản cũ?", "Standalone PresenceLock may be set to start at login. Enable Launch at Login for HyperMac and retire the old app?"))
                            .font(.system(size: FS.caption))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Button(tr("Bật & dọn bản cũ", "Enable & Retire")) {
                            manager.confirmEnableLaunchAtLoginAndRetireLegacy()
                        }
                        .font(.system(size: FS.caption, weight: .semibold))
                        .controlSize(.mini)
                        Button(tr("Không cần", "Skip")) {
                            manager.dismissLaunchAtLoginConfirmationAndRetireLegacy()
                        }
                        .font(.system(size: FS.caption))
                        .controlSize(.mini)
                    }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: Rad.sm).fill(Tone.warn.opacity(0.12)))
            }

            // Camera Permission warning banner when enabled, camera hardware exists, and missing
            if manager.isFeatureEnabled && manager.hasCameraHardware && !manager.isBlockedByRunningStandalone && !manager.isMigratingLegacy && manager.snapshot.state == .permissionRequired {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: FS.caption, weight: .semibold))
                        .foregroundStyle(Tone.warn)
                    Text(tr("Cần cấp quyền Camera để phát hiện bạn rời khỏi bàn.", "Camera permission is required to detect when you step away."))
                        .font(.system(size: FS.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(tr("Cấp quyền", "Grant")) {
                        permissionsManager.openCameraSettings()
                    }
                    .font(.system(size: FS.caption, weight: .semibold))
                    .controlSize(.mini)
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: Rad.sm).fill(Tone.warn.opacity(0.12)))
            }

            if manager.isExpanded {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    // Quick Actions Row
                    HStack(spacing: 6) {
                        Button {
                            manager.togglePauseResume()
                        } label: {
                            Label(
                                isPaused ? tr("Tiếp tục", "Resume") : tr("Tạm dừng", "Pause"),
                                systemImage: isPaused ? "play.fill" : "pause.fill"
                            )
                            .font(.system(size: FS.caption, weight: .medium))
                        }
                        .controlSize(.small)
                        .disabled(!manager.isFeatureEnabled || !manager.hasCameraHardware || manager.isBlockedByRunningStandalone || manager.isMigratingLegacy || manager.isInhibitedByHyperMac || manager.snapshot.state == .pausedScreenLocked)

                        Button {
                            manager.checkNow()
                        } label: {
                            Label(tr("Kiểm tra ngay", "Check Now"), systemImage: "camera.viewfinder")
                                .font(.system(size: FS.caption, weight: .medium))
                        }
                        .controlSize(.small)
                        .disabled(!manager.isFeatureEnabled || !manager.hasCameraHardware || manager.isBlockedByRunningStandalone || manager.isMigratingLegacy || manager.isInhibitedByHyperMac || manager.snapshot.state != .monitoring)

                        Spacer()

                        if manager.snapshot.autoLockCount > 0 {
                            let count = manager.snapshot.autoLockCount
                            Text(
                                manager.snapshot.isDryRun
                                    ? tr("Khóa thử: \(count)", "Dry-run: \(count)")
                                    : tr("Đã khóa: \(count)", "Locks: \(count)")
                            )
                                .font(.system(size: FS.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Idle Interval Configuration
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(tr("Đứng yên trước khi kiểm tra:", "Idle before camera check:"))
                                .font(.system(size: FS.caption, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            TextField("5", text: $manager.intervalInputText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: FS.caption, design: .monospaced))
                                .multilineTextAlignment(.trailing)
                                .frame(width: 48)
                                .onSubmit { manager.commitIntervalInput() }
                            Text(tr("giây", "sec"))
                                .font(.system(size: FS.caption))
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 5) {
                            ForEach(intervalPresets, id: \.self) { sec in
                                let active = Int(manager.snapshot.checkIntervalSeconds) == sec
                                Button("\(sec)s") {
                                    manager.applyIntervalSeconds(TimeInterval(sec))
                                }
                                .font(.system(size: FS.caption, weight: active ? .semibold : .regular))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(active ? Color.accentColor : Color.primary.opacity(0.07))
                                )
                                .foregroundStyle(active ? Color.white : Color.primary)
                                .buttonStyle(.plain)
                            }
                            Spacer()
                        }
                    }

                    Divider()

                    // Active Schedule & Weekdays Configuration
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(tr("Khung giờ hoạt động", "Active schedule"))
                                .font(.system(size: FS.caption, weight: .semibold))
                            Spacer()
                            Toggle("", isOn: Binding<Bool>(
                                get: { manager.snapshot.activeSchedule.isEnabled },
                                set: { manager.setScheduleEnabled($0) }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                        }

                        if manager.snapshot.activeSchedule.isEnabled {
                            HStack(spacing: 6) {
                                Text(tr("Từ", "From"))
                                    .font(.system(size: FS.caption))
                                    .foregroundStyle(.secondary)
                                TextField("09:00", text: $manager.scheduleStartText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: FS.caption, design: .monospaced))
                                    .frame(width: 62)
                                    .onSubmit { _ = manager.commitScheduleInputs() }

                                Text(tr("đến", "to"))
                                    .font(.system(size: FS.caption))
                                    .foregroundStyle(.secondary)
                                TextField("17:30", text: $manager.scheduleEndText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: FS.caption, design: .monospaced))
                                    .frame(width: 62)
                                    .onSubmit { _ = manager.commitScheduleInputs() }

                                Spacer()

                                Button(tr("Áp dụng", "Apply")) {
                                    _ = manager.commitScheduleInputs()
                                }
                                .font(.system(size: FS.caption, weight: .medium))
                                .controlSize(.mini)
                            }

                            // 7-day Weekday selector (T2..CN)
                            HStack(spacing: 4) {
                                ForEach(Weekday.displayOrder, id: \.self) { day in
                                    let selected = manager.snapshot.activeSchedule.activeWeekdays.contains(day)
                                    Button {
                                        manager.toggleWeekday(day)
                                    } label: {
                                        Text(day.shortLabel)
                                            .font(.system(size: FS.caption, weight: selected ? .semibold : .regular))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 3.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 5)
                                                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.07))
                                            )
                                            .foregroundStyle(selected ? Color.white : Color.primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack(spacing: 6) {
                                Button(tr("T2–T6", "Mon–Fri")) {
                                    manager.selectWeekdayPreset(Weekday.mondayToFriday)
                                }
                                .font(.system(size: FS.caption))
                                .controlSize(.mini)

                                Button(tr("Cả tuần", "Every day")) {
                                    manager.selectWeekdayPreset(Weekday.allDays)
                                }
                                .font(.system(size: FS.caption))
                                .controlSize(.mini)

                                Button(tr("Mặc định", "Default")) {
                                    manager.applyDefaultOfficeHours()
                                }
                                .font(.system(size: FS.caption))
                                .controlSize(.mini)

                                Spacer()
                            }

                            if let err = manager.scheduleValidationError {
                                Text(err)
                                    .font(.system(size: FS.caption))
                                    .foregroundStyle(Tone.bad)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if manager.snapshot.activeSchedule.activeWeekdays.isEmpty {
                                Text(tr("Chưa chọn ngày nào — tự khóa sẽ tạm nghỉ.", "No weekdays selected — auto-lock stays paused."))
                                    .font(.system(size: FS.caption))
                                    .foregroundStyle(Tone.warn)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text(tr("Đang chạy 24/7 mọi ngày trong tuần.", "Running 24/7 every day of the week."))
                                .font(.system(size: FS.caption))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!manager.isFeatureEnabled)
                .opacity(manager.isFeatureEnabled ? 1.0 : 0.55)
            }
        }
        .padding(10)
        .cardBackground()
        .onDisappear {
            manager.commitAllPendingInputs()
        }
    }

    private var isPaused: Bool {
        switch manager.snapshot.state {
        case .pausedByUser, .idle, .permissionRequired:
            return true
        case .monitoring, .checking, .pausedOutsideSchedule, .pausedScreenLocked:
            return false
        }
    }

    private var hasActiveFailure: Bool {
        manager.isFeatureEnabled
            && manager.hasCameraHardware
            && !manager.isInhibitedByHyperMac
            && manager.snapshot.state == .monitoring
            && manager.snapshot.lastFailureMessage != nil
    }

    private var headerIconName: String {
        guard manager.isFeatureEnabled else { return "lock.slash" }
        if !manager.hasCameraHardware { return "video.slash" }
        if manager.isBlockedByRunningStandalone { return "exclamationmark.triangle.fill" }
        if manager.isInhibitedByHyperMac { return "rectangle.on.rectangle.angled" }
        if hasActiveFailure { return "exclamationmark.triangle.fill" }
        switch manager.snapshot.state {
        case .monitoring, .checking: return "lock.shield.fill"
        case .pausedOutsideSchedule: return "clock.badge.checkmark"
        case .pausedByUser, .idle: return "pause.circle.fill"
        case .pausedScreenLocked: return "lock.fill"
        case .permissionRequired: return "exclamationmark.triangle.fill"
        }
    }

    private var headerIconColor: Color {
        guard manager.isFeatureEnabled else { return .secondary }
        if !manager.hasCameraHardware { return .secondary }
        if manager.isBlockedByRunningStandalone || manager.isInhibitedByHyperMac || hasActiveFailure { return Tone.warn }
        switch manager.snapshot.state {
        case .monitoring, .checking: return Color.accentColor
        case .permissionRequired: return Tone.warn
        case .pausedOutsideSchedule, .pausedByUser, .idle, .pausedScreenLocked: return .secondary
        }
    }

    private var subtitleText: String {
        guard manager.isFeatureEnabled else {
            return tr("Đang tắt · Tự khóa khi rời khỏi máy", "Disabled · Auto-lock when stepping away")
        }
        if !manager.hasCameraHardware {
            return tr("Không phát hiện camera trên máy Mac này", "No camera detected on this Mac")
        }
        if manager.isBlockedByRunningStandalone {
            return tr("Bản PresenceLock cũ vẫn đang chạy — hãy thoát bản cũ", "Standalone PresenceLock is still running — quit it first")
        }
        if manager.isMigratingLegacy {
            return tr("Đang đồng bộ cài đặt từ PresenceLock…", "Migrating PresenceLock settings…")
        }
        if let reason = manager.inhibitReason {
            return reason
        }
        if hasActiveFailure, let failure = manager.snapshot.lastFailureMessage {
            return failure
        }
        let scheduleSummary = manager.snapshot.activeSchedule.displaySummary
        switch manager.snapshot.state {
        case .monitoring:
            if manager.snapshot.isDryRun {
                return tr("Đang giám sát (Dry-run, \(Int(manager.snapshot.checkIntervalSeconds))s) · \(scheduleSummary)", "Monitoring (Dry-run, \(Int(manager.snapshot.checkIntervalSeconds))s) · \(scheduleSummary)")
            }
            return tr("Đang giám sát (\(Int(manager.snapshot.checkIntervalSeconds))s) · \(scheduleSummary)", "Monitoring (\(Int(manager.snapshot.checkIntervalSeconds))s) · \(scheduleSummary)")
        case .checking:
            return tr("Đang kiểm tra camera…", "Checking camera…")
        case .pausedOutsideSchedule:
            return tr("Ngoài khung giờ · \(scheduleSummary)", "Outside schedule · \(scheduleSummary)")
        case .pausedByUser:
            return tr("Đang tạm dừng · \(scheduleSummary)", "Paused · \(scheduleSummary)")
        case .pausedScreenLocked:
            return tr("Màn hình đang khóa", "Screen is locked")
        case .permissionRequired:
            return tr("Cần cấp quyền Camera để hoạt động", "Camera permission required")
        case .idle:
            return tr("Sẵn sàng · \(scheduleSummary)", "Ready · \(scheduleSummary)")
        }
    }

    private var subtitleColor: Color {
        guard manager.isFeatureEnabled else { return .secondary }
        if !manager.hasCameraHardware { return .secondary }
        if manager.isBlockedByRunningStandalone || manager.isInhibitedByHyperMac || hasActiveFailure || manager.snapshot.state == .permissionRequired {
            return Tone.warn
        }
        if manager.snapshot.state == .monitoring || manager.snapshot.state == .checking {
            return Tone.good
        }
        return .secondary
    }
}
