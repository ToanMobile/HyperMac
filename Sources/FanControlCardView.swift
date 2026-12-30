// Hallmark · component: fan status · theme: HyperMac native · pre-emit critique: P4 H4 E4 S5 R5 V4
import SwiftUI

/// Thẻ điều khiển quạt gọn 1 khối: Hệ thống / Theo nhiệt / Medium / High + thanh trượt thủ công.
struct FanControlCardView: View {
    @ObservedObject var fan: FanManager

    private var isFollowingSystemRPM: Bool {
        fan.mode == .system || (fan.mode == .curve && !fan.isCurveEngaged)
    }

    var body: some View {
        if fan.fanCount > 0 {
            VStack(alignment: .leading, spacing: 7) {
                header
                modeRow
                if fan.mode == .curve {
                    curveSection
                }
                sliderRow
                statusRow
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: Rad.md, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: Rad.md).stroke(Color.primary.opacity(0.06), lineWidth: 1))
            )
            .onAppear { syncSlider() }
            .onChange(of: fan.targetRPM) { if !fan.isDragging { syncSlider() } }
            .onChange(of: fan.mode) { if !fan.isDragging { syncSlider() } }
            .onChange(of: fan.isCurveEngaged) { if !fan.isDragging { syncSlider() } }
            // Bám theo tốc độ quạt thực tế khi Hệ thống đang quản lý (kể cả lúc Theo nhiệt đang chờ máy mát).
            .onChange(of: fan.currentRPM) {
                if !fan.isDragging && isFollowingSystemRPM { syncSlider() }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "fanblades.fill")
                    .font(.system(size: FS.title, weight: .bold))
                    .foregroundStyle(.secondary)
                Text(fan.fanCount > 1 ? tr("Quạt (\(fan.fanCount))", "Fans (\(fan.fanCount))") : tr("Quạt", "Fan"))
                    .font(.system(size: FS.body, weight: .bold))
                Spacer()
                Text(fan.isRPMAvailable ? "\(Self.fmt(fan.currentRPM)) RPM" : tr("Chưa đọc được RPM", "RPM unavailable"))
                    .font(.system(size: FS.body, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            rpmBar
        }
    }

    /// Thanh RPM thực tế (0 → max), như thanh quạt trong iStat Menus.
    private var rpmBar: some View {
        GeometryReader { geo in
            let ratio = fan.maxRPM > 0 ? min(max(fan.currentRPM / fan.maxRPM, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(fan.mode == .curve && fan.isCurveEngaged ? Color.orange : Color.accentColor)
                    .frame(width: max(ratio > 0 ? 4 : 0, geo.size.width * ratio))
                    .animation(.easeOut(duration: 0.25), value: ratio)
            }
        }
        .frame(height: 5)
        .accessibilityLabel(tr("Tốc độ quạt thực tế", "Actual fan speed"))
        .accessibilityValue("\(Self.fmt(fan.currentRPM)) RPM")
    }

    private static func fmt(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: v.rounded())) ?? "\(Int(v))"
    }

    private var modeRow: some View {
        HStack(spacing: 5) {
            modeButton(tr("Hệ thống", "System"), active: fan.mode == .system, isSystem: true) { fan.selectSystem() }
            modeButton(tr("Theo nhiệt", "Auto Curve"), active: fan.mode == .curve) { fan.selectCurve() }
            modeButton("Medium", active: fan.mode == .medium) { fan.selectMedium() }
            modeButton("High", active: fan.mode == .high) { fan.selectHigh() }
        }
    }

    private var curveSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: fan.isCurveEngaged ? "flame.fill" : "chart.xyaxis.line")
                    .font(.system(size: FS.caption, weight: .semibold))
                    .foregroundStyle(fan.isCurveEngaged ? .orange : Color.accentColor)
                Text(tr("Theo nhiệt độ", "Thermal Curve"))
                    .font(.system(size: FS.caption, weight: .semibold))
                if let t = fan.lastCurveTempC {
                    let badgeText = fan.isCurveEngaged
                        ? tr("Đang chạy · \(Int(t.rounded()))°C", "Active · \(Int(t.rounded()))°C")
                        : tr("Hệ thống · \(Int(t.rounded()))°C", "System · \(Int(t.rounded()))°C")
                    Text(badgeText)
                        .font(.system(size: FS.caption, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill((fan.isCurveEngaged ? Color.orange : Color.accentColor).opacity(0.14)))
                        .foregroundStyle(fan.isCurveEngaged ? .orange : Color.accentColor)
                }
                Spacer()
                Button {
                    fan.resetCurveToDefault()
                } label: {
                    Text(tr("Mặc định", "Reset"))
                        .font(.system(size: FS.caption))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            // Thermal Source Picker
            HStack(spacing: 4) {
                ForEach(FanThermalSource.allCases) { src in
                    let active = fan.curveProfile.source == src
                    Button {
                        fan.setCurveSource(src)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: src.iconName)
                                .font(.system(size: FS.caption))
                            Text(tr(src.labelVI, src.labelEN))
                                .font(.system(size: FS.caption, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3.5)
                        .background(RoundedRectangle(cornerRadius: Rad.sm).fill(active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)))
                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            // System-when-cool toggle
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tr(
                        "Để Hệ thống khi mát (≤ \(Int(fan.curveProfile.startTempC))°C)",
                        "System control when cool (≤ \(Int(fan.curveProfile.startTempC))°C)"
                    ))
                    .font(.system(size: FS.caption, weight: .medium))
                    .foregroundStyle(.primary)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { fan.curveProfile.systemWhenCool },
                        set: { fan.setCurveSystemWhenCool($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }
                Text(fan.curveProfile.systemWhenCool
                     ? tr("Tăng mượt khi > \(Int(fan.curveProfile.startTempC))°C, giảm tương ứng và trả Hệ thống ≤ \(Int(fan.curveProfile.releaseTempC))°C",
                          "Ramps up smoothly over \(Int(fan.curveProfile.startTempC))°C, slows down as it cools, returns to System ≤ \(Int(fan.curveProfile.releaseTempC))°C")
                     : tr("Luôn điều khiển quạt liên tục theo đường cong ở mọi mức nhiệt",
                          "Continuously controls fans along the curve at all temperatures"))
                    .font(.system(size: FS.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Visual Curve Plot (40°C → 105°C) with shaded System zone and live temperature dot
            Canvas { ctx, size in
                let minT = 40.0, maxT = 105.0
                let nodes = fan.curveProfile.nodes
                guard nodes.count >= 2 else { return }

                func pt(_ temp: Double, _ pct: Double) -> CGPoint {
                    let x = CGFloat((temp - minT) / (maxT - minT)) * size.width
                    let y = size.height - CGFloat(pct / 100.0) * size.height
                    return CGPoint(x: min(max(x, 0), size.width), y: min(max(y, 0), size.height))
                }

                // Shaded macOS System zone left of startTempC when systemWhenCool is enabled
                if fan.curveProfile.systemWhenCool {
                    let startX = pt(nodes[0].tempC, 0).x
                    let zone = CGRect(x: 0, y: 0, width: startX, height: size.height)
                    ctx.fill(Path(zone), with: .color(.primary.opacity(0.045)))
                }

                // Gridlines
                for gridY in [0.25, 0.5, 0.75] {
                    var g = Path()
                    g.move(to: CGPoint(x: 0, y: size.height * gridY))
                    g.addLine(to: CGPoint(x: size.width, y: size.height * gridY))
                    ctx.stroke(g, with: .color(.primary.opacity(0.07)), lineWidth: 1)
                }

                // Curve polyline
                var line = Path()
                if fan.curveProfile.systemWhenCool {
                    let releaseT = fan.curveProfile.releaseTempC
                    let floorPct = min(nodes[0].speedPercent, 30.0)
                    line.move(to: pt(releaseT, floorPct))
                    for n in nodes { line.addLine(to: pt(n.tempC, n.speedPercent)) }
                } else {
                    line.move(to: pt(minT, nodes[0].speedPercent))
                    for n in nodes { line.addLine(to: pt(n.tempC, n.speedPercent)) }
                }
                line.addLine(to: pt(maxT, nodes.last?.speedPercent ?? 100))
                let curveColor: Color = fan.isCurveEngaged ? .orange : .accentColor
                ctx.stroke(line, with: .color(curveColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                // Nodes
                for n in nodes {
                    let p = pt(n.tempC, n.speedPercent)
                    let dot = CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)
                    ctx.fill(Path(ellipseIn: dot), with: .color(curveColor))
                }

                // Live current-temperature marker (plots actual verified fan target when engaged #609)
                if let liveT = fan.lastCurveTempC, liveT.isFinite {
                    let clampedT = min(max(liveT, minT), maxT)
                    let livePct = (fan.isCurveEngaged && fan.targetRPM > 0)
                        ? Double(fan.percent(forRPM: fan.targetRPM))
                        : Double(fan.percent(forRPM: fan.currentRPM))
                    let p = pt(clampedT, livePct)
                    var vline = Path()
                    vline.move(to: CGPoint(x: p.x, y: 0))
                    vline.addLine(to: CGPoint(x: p.x, y: size.height))
                    ctx.stroke(vline, with: .color((fan.isCurveEngaged ? Color.orange : Color.secondary).opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    let ring = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
                    ctx.fill(Path(ellipseIn: ring), with: .color(fan.isCurveEngaged ? .orange : .primary))
                }
            }
            .frame(height: 56)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: Rad.sm).fill(Color.primary.opacity(0.03)))

            // Editable Node Rows (1°C temp step, 5% speed step)
            VStack(spacing: 4) {
                ForEach(fan.curveProfile.nodes) { node in
                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            Button("-") { fan.updateCurveNode(id: node.id, tempC: node.tempC - 1) }
                                .buttonStyle(.plain).frame(width: 16, height: 16).background(Circle().fill(Color.primary.opacity(0.07)))
                            Text("\(Int(node.tempC))°C")
                                .font(.system(size: FS.caption, weight: .semibold, design: .rounded))
                                .monospacedDigit().frame(minWidth: 36)
                            Button("+") { fan.updateCurveNode(id: node.id, tempC: node.tempC + 1) }
                                .buttonStyle(.plain).frame(width: 16, height: 16).background(Circle().fill(Color.primary.opacity(0.07)))
                        }
                        Image(systemName: "arrow.right")
                            .font(.system(size: FS.caption))
                            .foregroundStyle(.tertiary)
                        HStack(spacing: 3) {
                            Button("-") { fan.updateCurveNode(id: node.id, speedPercent: node.speedPercent - 5) }
                                .buttonStyle(.plain).frame(width: 16, height: 16).background(Circle().fill(Color.primary.opacity(0.07)))
                            Text("\(Int(node.speedPercent))%")
                                .font(.system(size: FS.caption, weight: .semibold, design: .rounded))
                                .monospacedDigit().frame(minWidth: 34)
                            Button("+") { fan.updateCurveNode(id: node.id, speedPercent: node.speedPercent + 5) }
                                .buttonStyle(.plain).frame(width: 16, height: 16).background(Circle().fill(Color.primary.opacity(0.07)))
                        }
                        Spacer()
                        Text("\(Self.fmt(fan.rpm(forPercent: node.speedPercent))) RPM")
                            .font(.system(size: FS.caption, design: .rounded))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: Rad.sm)
                .fill(fan.isCurveEngaged ? Color.orange.opacity(0.06) : Color.primary.opacity(0.035))
        )
    }

    private func modeButton(_ title: String, active: Bool, isSystem: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: isSystem ? action : handleModeTap(action)) {
            Text(title)
                .font(.system(size: FS.label, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: Rad.sm).fill(active ? Color.accentColor : Color.primary.opacity(0.07)))
                .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .disabled(!isSystem && !fan.isAvailable)
    }

    /// Nếu chưa có helper thì bấm bất kỳ chế độ nào ngoài System sẽ mở cài đặt helper.
    private func handleModeTap(_ action: @escaping () -> Void) -> () -> Void {
        return {
            if !fan.isHelperReady {
                fan.installHelperIfNeeded()
            } else {
                action()
            }
        }
    }

    private var sliderRow: some View {
        VStack(spacing: 3) {
            HStack {
                Text(sliderCaption)
                    .font(.system(size: FS.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                if (!isFollowingSystemRPM && fan.targetRPM > 0) || fan.isDragging {
                    let displayRPM = (!fan.isDragging && !fan.isBusy && !isFollowingSystemRPM && fan.targetRPM > 0)
                        ? fan.targetRPM
                        : fan.rpm(forPercent: fan.sliderPercent)
                    Text("\(Self.fmt(displayRPM)) RPM (\(Int(fan.sliderPercent.rounded()))%)")
                        .font(.system(size: FS.label, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
            }
            Slider(
                value: $fan.sliderPercent,
                in: Double(fan.minPercent)...100,
                onEditingChanged: { editing in
                    fan.isDragging = editing
                    if !editing { commitSlider() }
                }
            )
            .controlSize(.small)
            .disabled(!fan.isHelperReady || !fan.isAvailable || fan.mode == .unknown)
            .accessibilityLabel(tr("Tốc độ quạt thủ công", "Manual fan speed"))
            .accessibilityValue("\(Int(fan.sliderPercent.rounded()))%")
            HStack {
                Text("\(Self.fmt(fan.minRPM)) RPM")
                Spacer()
                Text("\(Self.fmt(fan.maxRPM)) RPM")
            }
            .font(.system(size: FS.caption))
            .foregroundStyle(.tertiary)
        }
    }

    private var sliderCaption: String {
        switch fan.mode {
        case .unknown:
            return tr("Chưa xác nhận trạng thái quạt", "Fan state unconfirmed")
        case .system:
            return tr("Tự động (hệ thống) · kéo để đặt tay", "Automatic (system) · drag to set manually")
        case .curve:
            if fan.isCurveEngaged {
                return tr("Theo nhiệt độ (tăng/giảm tự động)", "Thermal curve (auto-ramping)")
            } else {
                return tr("Đang để Hệ thống · kích hoạt > \(Int(fan.curveProfile.startTempC))°C",
                          "System idle · activates over \(Int(fan.curveProfile.startTempC))°C")
            }
        case .manual:
            return tr("Thủ công", "Manual")
        case .medium, .high:
            return tr("Tốc độ đặt", "Target speed")
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if fan.isBusy {
            Label(tr("Đang áp dụng và xác minh…", "Applying and verifying…"), systemImage: "hourglass")
                .font(.system(size: FS.caption)).foregroundStyle(.secondary)
        }
        if let msg = fan.errorMessage {
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: FS.caption))
                .foregroundStyle(.orange)
        }
        if let notice = fan.yieldNotice {
            Label(notice, systemImage: "info.circle")
                .font(.system(size: FS.caption))
                .foregroundStyle(.secondary)
        }
        if !fan.isHelperReady {
            Button {
                fan.installHelperIfNeeded()
            } label: {
                Label(tr("Cài/cập nhật helper để điều khiển quạt",
                         "Install/update helper to control the fan"),
                      systemImage: "lock.shield")
                    .font(.system(size: FS.caption, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        } else if fan.errorMessage == nil && fan.safetyTripped {
            if fan.safetyTripCause == .missingSensor {
                Label(tr("Thiếu dữ liệu cảm biến: quạt do hệ thống điều khiển.", "Sensor unavailable: fan under system control."),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: FS.caption))
                    .foregroundStyle(.orange)
            } else {
                Label(tr("Quá nóng: quạt do hệ thống điều khiển.", "Too hot: fan under system control."),
                      systemImage: "flame.fill")
                    .font(.system(size: FS.caption))
                    .foregroundStyle(.red)
            }
        } else if fan.mode == .medium || fan.mode == .high || fan.mode == .manual {
            Text(tr("Chế độ cố định · tự trả Hệ thống nếu vượt ngưỡng an toàn (95°C/105°C)",
                    "Fixed speed · automatically returns to System at safety limits (95°C/105°C)"))
                .font(.system(size: FS.caption))
                .foregroundStyle(.tertiary)
        }
    }

    private func syncSlider() {
        if isFollowingSystemRPM || fan.targetRPM <= 0 {
            fan.sliderPercent = max(Double(fan.minPercent), Double(fan.percent(forRPM: fan.currentRPM)))
        } else {
            fan.sliderPercent = Double(fan.percent(forRPM: fan.targetRPM))
        }
    }

    private func commitSlider() {
        guard fan.isHelperReady else { return }
        fan.setManual(rpm: fan.rpm(forPercent: fan.sliderPercent))
    }
}
