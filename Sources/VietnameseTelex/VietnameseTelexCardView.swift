// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — Vietnamese Telex Card View (Shortcuts Tab)

import SwiftUI

public struct VietnameseTelexCardView: View {
    @ObservedObject var manager: VietnameseTelexManager
    @ObservedObject var permissionsManager: PermissionsManager

    @MainActor
    public init(
        manager: VietnameseTelexManager? = nil,
        permissionsManager: PermissionsManager? = nil
    ) {
        self.manager = manager ?? .shared
        self.permissionsManager = permissionsManager ?? .shared
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header Row
            HStack(spacing: 8) {
                Image(systemName: "character.bubble.fill")
                    .font(.system(size: FS.title))
                    .foregroundStyle(manager.config.isFeatureEnabled ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(tr("Bộ gõ Tiếng Việt", "Vietnamese Input"))
                            .font(.system(size: FS.label, weight: .semibold))
                            .lineLimit(1)

                        if manager.config.isFeatureEnabled && manager.config.toggleHotkeyEnabled {
                            Text("⌃⇧")
                                .font(.system(size: FS.caption, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                        }
                    }

                    Text(subtitleText)
                        .font(.system(size: FS.caption))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                // Quick V / E toggle pill when active
                if manager.status == .activeVietnamese || manager.status == .activeEnglish {
                    Button {
                        manager.toggleVietnameseMode()
                    } label: {
                        Text(manager.config.isVietnameseEnabled ? "V" : "E")
                            .font(.system(size: FS.caption, weight: .bold, design: .rounded))
                            .foregroundStyle(manager.config.isVietnameseEnabled ? Color.white : Color.primary)
                            .frame(minWidth: 22)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(
                                    manager.config.isVietnameseEnabled
                                        ? Color.accentColor
                                        : Color.primary.opacity(0.10)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(tr("Bấm để chuyển nhanh Tiếng Việt (V) / English (E)", "Click to toggle Vietnamese (V) / English (E)"))
                }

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
                    get: { manager.config.isFeatureEnabled },
                    set: { manager.setFeatureEnabled($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }

            // Contextual warning banners (visible even when collapsed so user knows why typing is paused)
            if let warning = warningBanner {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: warning.icon)
                        .font(.system(size: FS.caption, weight: .semibold))
                        .foregroundStyle(Tone.warn)
                    Text(warning.message)
                        .font(.system(size: FS.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if warning.showAccessibilityButton {
                        Button(tr("Cấp quyền", "Grant")) {
                            permissionsManager.openAccessibilitySettings()
                        }
                        .font(.system(size: FS.caption, weight: .semibold))
                        .controlSize(.mini)
                    }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: Rad.sm).fill(Tone.warn.opacity(0.12)))
            }

            if manager.isExpanded {
                Divider()

                VStack(alignment: .leading, spacing: 7) {
                    // Input method selector
                    HStack {
                        Text(tr("Kiểu gõ", "Input method"))
                            .font(.system(size: FS.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding<VietnameseInputMethod>(
                            get: { manager.config.inputMethod },
                            set: { manager.setInputMethod($0) }
                        )) {
                            ForEach(VietnameseInputMethod.allCases) { method in
                                Text(method.displayName).tag(method)
                            }
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.mini)
                        .frame(maxWidth: 215)
                        .labelsHidden()
                    }

                    optionToggle(
                        title: tr("Đặt dấu kiểu mới (hoà, thuỷ)", "Modern tone placement (hoà, thuỷ)"),
                        isOn: Binding(get: { manager.config.modernTone }, set: { manager.setModernTone($0) })
                    )

                    optionToggle(
                        title: tr("Thông minh giữ tiếng Anh & code (VietTelex)", "Smart English & code restore (VietTelex)"),
                        isOn: Binding(get: { manager.config.smartEnglishRestore }, set: { manager.setSmartEnglishRestore($0) })
                    )

                    if manager.config.inputMethod != .vni {
                        optionToggle(
                            title: tr("Bỏ dấu tự do (nhana → nhân)", "Free mark placement"),
                            isOn: Binding(get: { manager.config.freeMarking }, set: { manager.setFreeMarking($0) })
                        )

                        optionToggle(
                            title: tr("Gõ nhanh phụ âm (cc→ch, tt→th…)", "Quick Telex (cc→ch, tt→th…)"),
                            isOn: Binding(get: { manager.config.quickTelex }, set: { manager.setQuickTelex($0) })
                        )

                        optionToggle(
                            title: tr("Phím [ → ơ, ] → ư", "Bracket vowels ([ → ơ, ] → ư)"),
                            isOn: Binding(get: { manager.config.bracketVowels }, set: { manager.setBracketVowels($0) })
                        )
                    }

                    optionToggle(
                        title: tr("Sửa gợi ý tự điền trình duyệt / Spotlight", "Fix browser & Spotlight autocomplete"),
                        isOn: Binding(get: { manager.config.fixAutocomplete }, set: { manager.setFixAutocomplete($0) })
                    )

                    optionToggle(
                        title: tr("Phím tắt ⌃⇧ chuyển nhanh Việt / Anh", "⌃⇧ hotkey to toggle V / E"),
                        isOn: Binding(get: { manager.config.toggleHotkeyEnabled }, set: { manager.setToggleHotkeyEnabled($0) })
                    )
                }
                .disabled(!manager.config.isFeatureEnabled)
                .opacity(manager.config.isFeatureEnabled ? 1.0 : 0.55)
            }
        }
        .padding(10)
        .cardBackground()
    }

    private func optionToggle(title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: FS.caption))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
    }

    private var subtitleText: String {
        switch manager.status {
        case .disabled:
            return tr("Đang tắt · Lõi VietTelex (MIT)", "Disabled · VietTelex Core (MIT)")
        case .needsAccessibility:
            return tr("Cần quyền Trợ năng (Accessibility) để bắt phím", "Requires Accessibility permission")
        case .conflictingInputSource(let name):
            return tr("Tạm nhường cho bộ gõ macOS (\(name))", "Yielding to macOS input (\(name))")
        case .conflictingExternalApp(let name):
            return tr("Tạm nhường cho \(name) đang chạy", "Yielding to running \(name)")
        case .secureInputBlocked(let appName):
            return tr("Secure Input đang bật (\(appName))", "Secure Input active (\(appName))")
        case .activeVietnamese:
            return tr("Đang gõ Tiếng Việt (\(manager.config.inputMethod.displayName))", "Vietnamese active (\(manager.config.inputMethod.displayName))")
        case .activeEnglish:
            if manager.config.toggleHotkeyEnabled {
                return tr("Đang gõ English · Bấm ⌃⇧ để bật Tiếng Việt", "English mode · Press ⌃⇧ for Vietnamese")
            }
            return tr("Đang gõ English · Bấm nút E để bật Tiếng Việt", "English mode · Click E for Vietnamese")
        }
    }

    private var subtitleColor: Color {
        switch manager.status {
        case .activeVietnamese: return Tone.good
        case .needsAccessibility, .conflictingInputSource, .conflictingExternalApp, .secureInputBlocked:
            return Tone.warn
        case .disabled, .activeEnglish:
            return .secondary
        }
    }

    private var warningBanner: (icon: String, message: String, showAccessibilityButton: Bool)? {
        switch manager.status {
        case .needsAccessibility:
            return (
                "hand.raised.fill",
                tr("Cấp quyền Trợ năng để gõ Tiếng Việt Telex trực tiếp trong mọi ứng dụng.", "Grant Accessibility to type Vietnamese Telex in every app."),
                true
            )
        case .conflictingInputSource(let name):
            return (
                "keyboard.badge.ellipsis",
                tr("macOS đang chọn nguồn gõ \"\(name)\". Hãy chuyển sang bàn phím ABC để dùng Telex của HyperMac (tránh gõ đúp).", "macOS is using \"\(name)\". Switch to ABC input source to use HyperMac Telex without double-conversion."),
                false
            )
        case .conflictingExternalApp(let name):
            return (
                "exclamationmark.triangle.fill",
                tr("Phát hiện bộ gõ ngoài \"\(name)\" đang chạy. HyperMac tạm nhường để tránh xung đột phím — hãy thoát \(name) nếu muốn dùng bộ gõ của HyperMac.", "External IME \"\(name)\" is running. HyperMac is yielding to prevent double-typing — quit \(name) to use HyperMac's Telex."),
                false
            )
        case .secureInputBlocked(let appName):
            return (
                "lock.fill",
                tr("Secure Input đang được giữ bởi \(appName) (ô mật khẩu). Rời ô mật khẩu để tiếp tục gõ Tiếng Việt.", "Secure Input is held by \(appName) (password field). Leave the field to resume Vietnamese typing."),
                false
            )
        case .disabled, .activeVietnamese, .activeEnglish:
            return nil
        }
    }
}
