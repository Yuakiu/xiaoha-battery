//
//  ContentView.swift
//  XiaohaBattery
//
//  UI mirroring the Xiaoha sections of NinebotDash's BatterySettingsView
//  (iOSApp/BatterySettingsView.swift in v1.5.0 by zyfzsi, GPLv3): the
//  "当前生效电量" live-status card and the "小哈锂电" settings section with
//  its bind-battery scanner sheet.
//

import CoreBluetooth
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var scanner: XiaohaScanner
    @State private var showBindSheet = false

    var body: some View {
        NavigationStack {
            Form {
                liveStatusSection
                xiaohaSection
            }
            .navigationTitle("小哈锂电电量")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showBindSheet) {
                BindBatterySheet { reading in
                    scanner.bind(reading)
                    showBindSheet = false
                }
                .environmentObject(scanner)
            }
        }
    }

    // MARK: - 当前生效电量

    private var liveStatusSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                if let reading = scanner.lastReading {
                    Text("小哈 \(reading.percent)%")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.cyan)
                } else {
                    Text("小哈 --%")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let reading = scanner.lastReading {
                HStack {
                    Label("最近小哈电量", systemImage: "bolt.batteryblock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(reading.percent)%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.green)
                }
                HStack {
                    Text("信号强度 RSSI")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(reading.rssi) dBm")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("更新时间")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(reading.observedAt, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if scanner.xiaohaEnabled {
                HStack {
                    Label(
                        scanner.liveActivityActive ? "实时活动上岛中" : "实时活动未开启",
                        systemImage: "platter.filled.top.iphone"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Text(scanner.liveActivityActive ? "锁屏 / 灵动岛显示中" : "—")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("当前生效电量")
        }
    }

    private var statusLine: String {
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
        if scanner.isBackgroundRestricted {
            return "后台扫描受限：尚未学到电池广播服务，锁屏期间保持最近电量"
        }
        if let bound = scanner.boundPrefix {
            return "已绑定 \(bound)，正按每 \(scanner.intervalSec) 秒扫描小哈电量"
        }
        if scanner.xiaohaEnabled {
            return "未绑定特定电池，正按每 \(scanner.intervalSec) 秒扫描小哈电量"
        }
        return "未开启小哈锂电定时扫描"
    }

    // MARK: - 小哈锂电设置

    private var xiaohaSection: some View {
        Section {
            Toggle("启用小哈锂电定时蓝牙扫描", isOn: $scanner.xiaohaEnabled)

            if scanner.xiaohaEnabled {
                Picker("扫描周期", selection: $scanner.intervalSec) {
                    Text("15 秒").tag(15)
                    Text("20 秒（推荐）").tag(20)
                    Text("30 秒").tag(30)
                    Text("60 秒（省电）").tag(60)
                }

                if let bound = scanner.boundPrefix {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已绑定小哈电池")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(bound)
                                .font(.subheadline.weight(.semibold).monospaced())
                                .foregroundStyle(.cyan)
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
                }

                HStack(spacing: 10) {
                    Button {
                        showBindSheet = true
                    } label: {
                        Label("扫描并绑定小哈", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .foregroundStyle(.black)

                    Spacer()

                    Button("立即扫一次") {
                        scanner.scanNow()
                    }
                    .buttonStyle(.bordered)
                }

                if scanner.isWindowScanning {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在扫描小哈电量…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("小哈锂电（独立于车机蓝牙）")
        } footer: {
            Text("自动识别附近小哈锂电的实时电量信号，无论是否连接九号车机蓝牙均可读取。建议绑定自己的电池以防等红灯时受邻车干扰。")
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
                    Text("未授予蓝牙权限，请在系统设置中允许本应用使用蓝牙")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else if scanner.bluetoothState == .poweredOff {
                    Text("系统蓝牙已关闭，请先打开蓝牙")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else if scanner.discoveredBatteries.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在搜索附近小哈锂电…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else {
                    ForEach(scanner.discoveredBatteries, id: \.devicePrefix) { item in
                        Button {
                            onBind(item)
                        } label: {
                            HStack {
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
}
