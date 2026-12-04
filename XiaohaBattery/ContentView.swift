//
//  ContentView.swift
//  XiaohaBattery
//
//  UI mirroring the Xiaoha sections of NinebotDash's BatterySettingsView
//  (iOSApp/BatterySettingsView.swift in v1.5.0 by zyfzsi, GPLv3): the
//  "当前生效电量" live-status card and the "小哈锂电" settings section with
//  its bind-battery scanner sheet. Presentation restyled as a card-based
//  dashboard: hero gauge ring, info chips, grouped controls, binding card.
//

import CoreBluetooth
import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var scanner: XiaohaScanner
    @State private var showBindSheet = false
    @State private var showLogSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heroSection
                    chipsRow
                    if scanner.isBackgroundRestricted {
                        restrictedHint
                    }
                    controlsSection
                    bindingSection
                    diagnosticsSection
                    footerCard
                    Text(appVersionText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(XiaohaPalette.canvas.ignoresSafeArea())
            .navigationTitle("小哈锂电电量")
            .navigationBarTitleDisplayMode(.inline)
            .preferredColorScheme(.light)
            .sheet(isPresented: $showBindSheet) {
                BindBatterySheet { reading in
                    scanner.bind(reading)
                    showBindSheet = false
                }
                .environmentObject(scanner)
            }
            .sheet(isPresented: $showLogSheet) {
                DiagnosticLogSheet()
            }
        }
    }

    // MARK: - Hero gauge （当前生效电量）

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("当前生效电量")
            VStack(spacing: 14) {
                gauge
                identityLine
                statusLine
            }
            .frame(maxWidth: .infinity)
            .cardStyle()
        }
    }

    private var gaugeColor: Color {
        guard let percent = scanner.lastReading?.percent else { return .gray }
        if percent >= 50 { return XiaohaPalette.mint }
        if percent >= 20 { return XiaohaPalette.amber }
        return XiaohaPalette.danger
    }

    private var gauge: some View {
        let percent = scanner.lastReading?.percent
        let fraction = Double(percent ?? 0) / 100.0
        return ZStack {
            Circle()
                .stroke(XiaohaPalette.track, lineWidth: 14)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(
                    LinearGradient(
                        colors: [gaugeColor, XiaohaPalette.blue],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    style: StrokeStyle(lineWidth: 14, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(.spring(response: 0.7, dampingFraction: 0.85), value: fraction)
            VStack(spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(percent.map { "\($0)" } ?? "--")
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("%")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text("当前电量")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 224, height: 224)
        .padding(.top, 4)
    }

    private var identityLine: some View {
        Group {
            if let bound = scanner.boundPrefix {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(bound)
                        .font(.subheadline.weight(.semibold).monospaced())
                }
            } else {
                Text("未绑定")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusLine: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { _ in
            HStack(spacing: 7) {
                if scanner.isWindowScanning {
                    PulsingDot()
                }
                Text(heroStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private var heroStatus: String {
        switch scanner.bluetoothState {
        case .poweredOff:
            return "系统蓝牙已关闭，请打开蓝牙后重试"
        case .unauthorized:
            return "未授予蓝牙权限，请在系统设置中允许本应用使用蓝牙"
        case .unsupported:
            return "此设备不支持蓝牙低功耗（BLE）"
        default:
            break
        }
        if scanner.isWindowScanning {
            return "正在扫描…"
        }
        if let reading = scanner.lastReading {
            let relative = Self.relativeFormatter.localizedString(
                for: reading.observedAt,
                relativeTo: Date()
            )
            return "上次更新 \(relative)"
        }
        if scanner.xiaohaEnabled {
            return "等待首次扫描"
        }
        return "未开启小哈锂电定时扫描"
    }

    // MARK: - Info chips

    private var chipsRow: some View {
        HStack(spacing: 10) {
            infoChip(
                icon: "antenna.radiowaves.left.and.right",
                title: "信号强度",
                value: scanner.lastReading.map { "\($0.rssi) dBm" } ?? "--"
            )
            infoChip(
                icon: "timer",
                title: "扫描周期",
                value: "\(scanner.intervalSec) 秒"
            )
            infoChip(
                icon: "platter.filled.top.iphone",
                title: "实时活动",
                value: scanner.liveActivityActive ? "已开启" : "未开启"
            )
        }
    }

    private func infoChip(icon: String, title: String, value: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(XiaohaPalette.cyan)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(
            XiaohaPalette.card,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    // MARK: - Background restriction hint

    private var restrictedHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
            Text("后台扫描受限，已保留上次读数")
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            Color.orange.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Controls （小哈锂电设置）

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("小哈锂电（独立于车机蓝牙）")
            VStack(spacing: 14) {
                Toggle(isOn: $scanner.xiaohaEnabled) {
                    Label("启用小哈锂电定时蓝牙扫描", systemImage: "bolt.batteryblock")
                }

                if scanner.xiaohaEnabled {
                    Divider()

                    // 周期选择（左，浅蓝胶囊）与扫描按钮（右，灰胶囊）合并为一行，等高对齐
                    HStack(spacing: 10) {
                        Picker("扫描周期", selection: $scanner.intervalSec) {
                            Text("15秒").tag(15)
                            Text("20秒（推荐）").tag(20)
                            Text("30秒").tag(30)
                            Text("1分钟").tag(60)
                            Text("2分钟").tag(120)
                            Text("3分钟").tag(180)
                        }
                        .pickerStyle(.menu)
                        .padding(.horizontal, 6)
                        .frame(height: 44)
                        .background(
                            XiaohaPalette.blue.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )

                        Button {
                            scanner.scanNow()
                        } label: {
                            HStack(spacing: 8) {
                                if scanner.isWindowScanning {
                                    ProgressView()
                                } else {
                                    Image(systemName: "dot.radiowaves.left.and.right")
                                }
                                Text(scanner.isWindowScanning ? "正在扫描小哈电量…" : "立即扫一次")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(
                                XiaohaPalette.softControl,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                        .disabled(scanner.isWindowScanning)
                    }

                    Divider()

                    // 灵动岛紧凑样式：图标+电量 / 只显电量，切换后立即重推
                    HStack {
                        Label("灵动岛样式", systemImage: "capsule.portrait")
                            .font(.subheadline)
                        Spacer()
                        Picker("灵动岛样式", selection: $scanner.compactStyle) {
                            Text("图标+电量").tag(0)
                            Text("只显电量").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 180)
                    }

                    Divider()

                    // 紧凑形态图标大小：8–16pt，调整后立即重推生效
                    HStack {
                        Label("图标大小", systemImage: "bolt.batteryblock")
                            .font(.subheadline)
                        Spacer()
                        Text("\(Int(scanner.compactIconSize)) pt")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper("", value: $scanner.compactIconSize, in: 8...16, step: 1)
                            .labelsHidden()
                    }

                    // 紧凑形态数字大小：9–16pt，调整后立即重推生效
                    HStack {
                        Label("数字大小", systemImage: "textformat.size")
                            .font(.subheadline)
                        Spacer()
                        Text("\(Int(scanner.compactFontSize)) pt")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper("", value: $scanner.compactFontSize, in: 9...16, step: 1)
                            .labelsHidden()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
    }

    // MARK: - Binding card

    private var bindingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("电池绑定")
            VStack(spacing: 12) {
                if let bound = scanner.boundPrefix {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("已绑定小哈电池")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(bound)
                                .font(.subheadline.weight(.semibold).monospaced())
                                .foregroundStyle(XiaohaPalette.cyan)
                            if let deviceID = scanner.boundDeviceID {
                                Text(deviceID)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer()
                        Button("解除绑定", role: .destructive) {
                            scanner.unbind()
                        }
                        .font(.caption.weight(.semibold))
                    }
                } else {
                    Text("未绑定特定电池（当前自动匹配信号最强的小哈电池）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        showBindSheet = true
                    } label: {
                        Label("扫描并绑定小哈", systemImage: "dot.radiowaves.left.and.right")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(XiaohaPalette.cyan)
                    .foregroundStyle(.black)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
    }

    // MARK: - Diagnostics （诊断日志）

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("诊断")
            Button {
                showLogSheet = true
            } label: {
                HStack(spacing: 10) {
                    Label("诊断日志", systemImage: "stethoscope")
                    Spacer()
                    Text("查看日志")
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardStyle()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Footer

    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "版本 \(version)（build \(build)）"
    }

    private var footerCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("工作原理", systemImage: "info.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("小哈锂电会把电量直接写进蓝牙广播名（HBB…SOC0XX），本应用只监听广播、无需连接即可读数。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("自动识别附近小哈锂电的实时电量信号，无论是否连接九号车机蓝牙均可读取。建议绑定自己的电池以防等红灯时受邻车干扰。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Helpers

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }
}

// MARK: - Light visual theme

private enum XiaohaPalette {
    static let canvas = Color(red: 0.953, green: 0.957, blue: 0.973) // #F3F4F8
    static let card = Color.white
    static let cyan = Color(red: 0.02, green: 0.72, blue: 0.88) // #05B8E0
    static let blue = Color(red: 0.18, green: 0.57, blue: 0.96) // #2E91F5
    static let mint = Color(red: 0.16, green: 0.75, blue: 0.48) // #29BF7A
    static let amber = Color(red: 0.96, green: 0.62, blue: 0.20)
    static let danger = Color(red: 0.91, green: 0.30, blue: 0.32)
    static let track = Color(red: 0.89, green: 0.90, blue: 0.93)
    static let softControl = Color(red: 0.94, green: 0.96, blue: 0.98)
}

// MARK: - Card styling

private extension View {
    func cardStyle() -> some View {
        padding(17)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(XiaohaPalette.card)
                    .shadow(color: Color.black.opacity(0.035), radius: 12, x: 0, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.white.opacity(0.85), lineWidth: 1)
            )
    }
}

// MARK: - Pulsing scan indicator

private struct PulsingDot: View {
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(XiaohaPalette.cyan)
            .frame(width: 8, height: 8)
            .opacity(pulsing ? 0.25 : 1)
            .scaleEffect(pulsing ? 0.7 : 1)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
    }
}

// MARK: - 扫描并绑定 sheet

private struct BindBatterySheet: View {
    @EnvironmentObject private var scanner: XiaohaScanner
    @Environment(\.dismiss) private var dismiss
    let onBind: (XiaohaBatteryReading) -> Void

    var body: some View {
        NavigationStack {
            List {
                if scanner.bluetoothState == .unauthorized {
                    hintRow("未授予蓝牙权限，请在系统设置中允许本应用使用蓝牙")
                } else if scanner.bluetoothState == .poweredOff {
                    hintRow("系统蓝牙已关闭，请先打开蓝牙")
                } else if scanner.discoveredBatteries.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在扫描附近的小哈电池…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else {
                    ForEach(sortedBatteries, id: \.devicePrefix) { item in
                        Button {
                            onBind(item)
                        } label: {
                            batteryRow(item)
                        }
                    }
                }
            }
            .navigationTitle("绑定小哈锂电")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { scanner.startBindScan() }
            .onDisappear { scanner.stopBindScan() }
        }
    }

    private var sortedBatteries: [XiaohaBatteryReading] {
        scanner.discoveredBatteries.sorted { $0.rssi > $1.rssi }
    }

    private func hintRow(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.vertical, 12)
    }

    private func batteryRow(_ item: XiaohaBatteryReading) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "wifi", variableValue: signalFraction(item.rssi))
                .font(.title3)
                .foregroundStyle(XiaohaPalette.cyan)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.devicePrefix)
                    .font(.subheadline.weight(.bold).monospaced())
                    .foregroundStyle(.primary)
                Text("当前电量 \(item.percent)%")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(item.rssi >= -65 ? "信号强" : (item.rssi >= -80 ? "信号中" : "信号弱"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(item.rssi) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    /// Maps RSSI (-90…-50 dBm typical) onto the wifi symbol's 0…1 fill.
    private func signalFraction(_ rssi: Int) -> Double {
        min(max((Double(rssi) + 90) / 40, 0.15), 1)
    }
}

// MARK: - 诊断日志 sheet

private struct DiagnosticLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button("复制全部") {
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                    }
                    Button("刷新") {
                        lines = XiaohaLog.all()
                    }
                    Button("清空", role: .destructive) {
                        XiaohaLog.clear()
                        lines = []
                    }
                }
                .buttonStyle(.bordered)
                .font(.caption.weight(.semibold))
                .padding(12)

                Divider()

                if lines.isEmpty {
                    Spacer()
                    Text("暂无日志")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .textSelection(.enabled)
                        .padding(12)
                    }
                }
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { lines = XiaohaLog.all() }
        }
    }
}
