//
//  XiaohaBatteryApp.swift
//  XiaohaBattery
//
//  Standalone Xiaoha lithium-battery charge viewer, extracted from
//  NinebotDash v1.5.0 by zyfzsi (GPLv3). See README.md.
//

import SwiftUI

@main
struct XiaohaBatteryApp: App {
    @StateObject private var scanner = XiaohaScanner()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(scanner)
        }
        .onChange(of: scenePhase) { newPhase in
            scanner.setAppInBackground(newPhase == .background)
        }
    }
}
