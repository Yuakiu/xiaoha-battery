//
//  XiaohaScanner.swift
//  XiaohaBattery
//
//  Standalone extraction of the periodic Xiaoha lithium-battery BLE
//  broadcast scanner from NinebotDash v1.5.0 by zyfzsi (GPLv3), originally
//  woven into iOSApp/CoreBluetoothTransport.swift. Only the Xiaoha parts
//  are kept: configureXiaohaScan, the repeating cycle timer, 4-second scan
//  windows, bound/unbound publish rules, advertised-service-UUID learning
//  for background filtering, and triggerXiaohaScanNow. Adapted into an
//  ObservableObject that owns its settings (UserDefaults) and published UI
//  state, plus an extra bind-scan mode used by the binding sheet.
//
//  How it works: Xiaoha batteries encode their charge in the BLE local
//  name (`HBB<serial>SOC0XX`). No connection is ever made — the app only
//  listens to advertisements in short periodic bursts.
//

import Combine
import CoreBluetooth
import Foundation
import SwiftUI

final class XiaohaScanner: NSObject, ObservableObject {
    // MARK: - Published UI state

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var lastReading: XiaohaBatteryReading?
    @Published private(set) var isWindowScanning = false
    @Published private(set) var isBackgroundRestricted = false
    @Published private(set) var liveActivityActive = false
    /// Distinct Xiaoha batteries seen during bind-scan, strongest first.
    @Published private(set) var discoveredBatteries: [XiaohaBatteryReading] = []

    // MARK: - Settings (persisted in UserDefaults)

    @Published var xiaohaEnabled: Bool {
        didSet {
            defaults.set(xiaohaEnabled, forKey: Keys.enabled)
            applySettings()
        }
    }
    @Published var intervalSec: Int {
        didSet {
            let clamped = min(max(intervalSec, 15), 180)
            if clamped != intervalSec { intervalSec = clamped }
            defaults.set(clamped, forKey: Keys.interval)
            applySettings()
        }
    }
    /// Compact Dynamic Island style: 0 = icon + percent, 1 = percent only.
    /// Carried into every Live Activity state; changing it re-pushes the
    /// current state so the island restyles immediately.
    @Published var compactStyle: Int {
        didSet {
            let clamped = min(max(compactStyle, 0), 1)
            if clamped != compactStyle { compactStyle = clamped }
            defaults.set(clamped, forKey: Keys.compactStyle)
            liveActivityManager.refreshAppearance()
        }
    }
    /// Compact island icon point size (8...16, default 10) and number
    /// point size (9...16, default 11); persisted and re-pushed live.
    @Published var compactIconSize: Double {
        didSet {
            let clamped = min(max(compactIconSize, 8), 16)
            if clamped != compactIconSize { compactIconSize = clamped }
            defaults.set(clamped, forKey: Keys.compactIconSize)
            liveActivityManager.refreshAppearance()
        }
    }
    @Published var compactFontSize: Double {
        didSet {
            let clamped = min(max(compactFontSize, 9), 16)
            if clamped != compactFontSize { compactFontSize = clamped }
            defaults.set(clamped, forKey: Keys.compactFontSize)
            liveActivityManager.refreshAppearance()
        }
    }
    @Published private(set) var boundPrefix: String?
    @Published private(set) var boundDeviceID: String?

    private enum Keys {
        static let enabled = "xiaoha.enabled"
        static let interval = "xiaoha.scanIntervalSec"
        static let boundPrefix = "xiaoha.boundPrefix"
        static let boundDeviceID = "xiaoha.boundDeviceID"
        static let compactStyle = "xiaoha.compactStyle"
        static let compactIconSize = "xiaoha.compactIconSize"
        static let compactFontSize = "xiaoha.compactFontSize"
    }

    private let defaults = UserDefaults.standard

    // MARK: - CoreBluetooth / scanner state (touched only on `queue`)

    private let queue = DispatchQueue(label: "com.xiaoha.battery.ble")
    private var central: CBCentralManager!

    private var windowActive = false
    private var pausedForBackground = false
    private var appInBackground = false
    private var bindScanActive = false
    /// Last percent logged per battery during the current bind scan, so the
    /// diagnostic log records first sightings and SOC changes only instead
    /// of every advertisement (see publishLocked).
    private var bindLogPercents: [String: Int] = [:]
    /// Continuous filtered scan held while backgrounded (replaces the
    /// window cycle there — see setAppInBackground).
    private var backgroundScanActive = false

    private var knownServiceUUIDs: [CBUUID] = []
    private var bestInWindow: XiaohaBatteryReading?
    private var windowPublishedCurrentPrefix = false

    private var lastPublishedPrefix: String?
    private var lastPublishedRssi: Int = Int.min
    private var lastPublishedPercent: Int = 0
    private var lastPublishedUptime: TimeInterval = 0

    private var cycleTimer: DispatchSourceTimer?
    private var windowStopWork: DispatchWorkItem?

    // Power backoff (miss stretching): consecutive windows that produced
    // no tracked-battery reading, and whether the current window did.
    private var consecutiveMisses = 0
    private var windowProducedReading = false

    // Foreground quick-stale: consecutive foreground windows that came
    // up empty; two in a row flag the Live Activity stale immediately
    // instead of waiting for its staleDate to lapse.
    private var emptyForegroundWindows = 0
    private var foregroundStaleMarked = false

    /// Last time the continuous background scan was force-restarted to
    /// bust CoreBluetooth's peripheral dedup cache (see didDiscover).
    private var lastBackgroundRestartUptime: TimeInterval = 0

    private var bindCandidates: [String: XiaohaBatteryReading] = [:]

    private let liveActivityManager = XiaohaLiveActivityManager()

    // MARK: - Init

    override init() {
        let storedInterval = defaults.object(forKey: Keys.interval) as? Int ?? 20
        intervalSec = min(max(storedInterval, 15), 180)
        compactStyle = min(max(defaults.object(forKey: Keys.compactStyle) as? Int ?? 0, 0), 1)
        compactIconSize = min(max(defaults.object(forKey: Keys.compactIconSize) as? Double ?? 10, 8), 16)
        compactFontSize = min(max(defaults.object(forKey: Keys.compactFontSize) as? Double ?? 11, 9), 16)
        xiaohaEnabled = defaults.bool(forKey: Keys.enabled)
        boundPrefix = defaults.string(forKey: Keys.boundPrefix)
        boundDeviceID = defaults.string(forKey: Keys.boundDeviceID)
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true,
            // Opt into state preservation/restoration: if iOS terminates
            // the app while it is backgrounded, it relaunches us for BLE
            // events and hands the scan back via willRestoreState.
            CBCentralManagerOptionRestoreIdentifierKey: "com.xiaoha.battery.central-restore"
        ])
        liveActivityManager.onActivityStateChange = { [weak self] active in
            DispatchQueue.main.async {
                self?.liveActivityActive = active
            }
        }
        liveActivityManager.staleIntervalProvider = { [weak self] in
            guard let self else { return 180 }
            // Safe: the BLE queue only ever asyncs to main, never syncs
            // back, so a queue.sync from the main-side publish funnel
            // (or from applySettings) cannot deadlock. The stale window
            // is the FINAL stale seconds, computed from the BASE
            // interval (not the backoff-stretched effective interval)
            // and split by app state:
            // - Foreground: 1.5x the base interval, clamped to 90–300s,
            //   so going out of range shows stale promptly.
            // - Background: 3x the base interval, clamped to 300–600s.
            //   A parked battery's SOC can sit unchanged for minutes
            //   while iOS suppresses its duplicate advertisements, so
            //   the short foreground window would false-gray a battery
            //   that never left range.
            return self.queue.sync {
                if self.appInBackground {
                    return min(max(self.intervalLocked * 3, 300), 600)
                }
                return min(max(self.intervalLocked * 1.5, 90), 300)
            }
        }
        liveActivityManager.compactStyleProvider = { [weak self] in
            self?.compactStyle ?? 0
        }
        liveActivityManager.compactSizeProvider = { [weak self] in
            (icon: self?.compactIconSize ?? 10, font: self?.compactFontSize ?? 11)
        }
        // didSet does not fire for values assigned in init — apply the
        // persisted settings (and any saved binding) once explicitly.
        applySettings()
    }

    // MARK: - Settings application (mirrors configureXiaohaScan)

    private func applySettings() {
        let enabled = xiaohaEnabled
        let interval = TimeInterval(intervalSec)
        let prefix = boundPrefix
        let deviceID = boundDeviceID
        let existing = lastReading
        if !enabled {
            liveActivityManager.end()
        } else if let existing {
            // Enabling with a reading on hand starts the Live Activity now.
            liveActivityManager.handle(reading: existing)
        }
        queue.async { [weak self] in
            guard let self else { return }
            let newPrefix = prefix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let newDeviceID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bindingChanged = (self.boundPrefixLocked != newPrefix) || (self.boundDeviceIDLocked != newDeviceID)
            self.boundPrefixLocked = newPrefix
            self.boundDeviceIDLocked = newDeviceID
            self.intervalLocked = interval
            if self.enabledLocked != enabled {
                XiaohaLog.event(enabled ? "扫描已启用" : "扫描已停用")
            }
            self.enabledLocked = enabled
            if !enabled || bindingChanged {
                self.lastPublishedPrefix = nil
                self.lastPublishedRssi = Int.min
                self.lastPublishedPercent = 0
                self.lastPublishedUptime = 0
                self.windowPublishedCurrentPrefix = false
            }
            self.updateBackgroundRestrictionFlagLocked()
            if enabled && !self.pausedForBackground {
                self.resumeScanningLocked()
            } else {
                self.backgroundScanActive = false
                self.stopCycleTimerLocked()
            }
        }
    }

    // Queue-confined mirrors of the settings (written via applySettings).
    private var enabledLocked = false
    private var intervalLocked: TimeInterval = 20
    private var boundPrefixLocked: String?
    private var boundDeviceIDLocked: String?

    // MARK: - Public actions

    /// Immediately triggers a single Xiaoha scan burst (if enabled).
    func scanNow() {
        queue.async { [weak self] in
            guard let self, self.enabledLocked, !self.pausedForBackground else { return }
            self.beginWindowLocked()
        }
    }

    /// Bind to a discovered battery (from the bind sheet).
    func bind(_ reading: XiaohaBatteryReading) {
        boundPrefix = reading.devicePrefix
        boundDeviceID = reading.deviceID
        defaults.set(reading.devicePrefix, forKey: Keys.boundPrefix)
        defaults.set(reading.deviceID, forKey: Keys.boundDeviceID)
        publish(reading)
        applySettings()
    }

    /// Remove the current binding (falls back to strongest-signal matching).
    func unbind() {
        boundPrefix = nil
        boundDeviceID = nil
        defaults.removeObject(forKey: Keys.boundPrefix)
        defaults.removeObject(forKey: Keys.boundDeviceID)
        applySettings()
    }

    /// Continuous scan used while the binding sheet is open.
    func startBindScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bindScanActive = true
            self.bindCandidates = [:]
            self.bindLogPercents = [:]
            self.publishDiscoveredLocked()
            self.syncScanLocked()
        }
    }

    func stopBindScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bindScanActive = false
            self.syncScanLocked()
        }
    }

    /// Called from the app's scene-phase observer (mirrors setAppBackgroundState).
    func setAppInBackground(_ inBackground: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            // Unfiltered scans are suspended by iOS in the background, so with
            // no learned service UUIDs the cycle pauses and the last reading
            // stays on screen. With learned UUIDs the app instead holds one
            // continuous filtered scan (see the background branch below).
            let pause = inBackground && self.knownServiceUUIDs.isEmpty
            let prevPaused = self.pausedForBackground
            let bgChanged = self.appInBackground != inBackground
            self.appInBackground = inBackground
            self.pausedForBackground = pause
            if bgChanged {
                XiaohaLog.event(inBackground ? "App 进入后台" : "App 回到前台")
            }
            // A foreground/background transition restarts the quick-stale
            // accounting: emptiness observed in one mode must not carry
            // into the other.
            self.emptyForegroundWindows = 0
            self.foregroundStaleMarked = false
            self.updateBackgroundRestrictionFlagLocked()

            if pause {
                if self.backgroundScanActive {
                    XiaohaLog.event("后台扫描已停止（后台受限暂停）")
                }
                self.backgroundScanActive = false
                self.stopCycleTimerLocked()
                return
            }
            if inBackground {
                // The window cycle cannot work here: dispatch timers do not
                // fire while the app is suspended, and a scan that was
                // stopped at the end of the last window delivers no wakes.
                // Hold a single continuous filtered scan instead — iOS
                // keeps it registered and wakes the app for the battery's
                // advertisements, and each wake publishes a fresh reading
                // (which is also what updates the Live Activity).
                if self.enabledLocked && !self.bindScanActive {
                    self.startBackgroundScanLocked()
                } else {
                    self.syncScanLocked()
                }
            } else {
                // Foreground again: drop the continuous background scan and
                // resume the periodic window cycle.
                let wasBackgroundScanning = self.backgroundScanActive
                self.backgroundScanActive = false
                if wasBackgroundScanning {
                    XiaohaLog.event("后台扫描已停止（回前台）")
                }
                // Clear the miss backoff too, so the first post-return
                // windows run at the base interval rather than the
                // stretched one and a re-appearing battery is picked up
                // (and the island un-stales) without extra delay.
                self.consecutiveMisses = 0
                if self.enabledLocked && (prevPaused || wasBackgroundScanning || self.cycleTimer == nil) {
                    self.rebuildCycleTimerLocked(fireImmediately: true)
                } else if bgChanged {
                    if self.enabledLocked {
                        self.beginWindowLocked()
                    } else {
                        self.syncScanLocked()
                    }
                } else {
                    self.syncScanLocked()
                }
            }
        }
    }

    // MARK: - Cycle timer (mirrors rebuildXiaohaCycleTimerOnQueue)

    /// Base interval stretched by the miss backoff: x2 per consecutive
    /// empty window, at most x4, and never beyond 180s.
    private var effectiveIntervalLocked: TimeInterval {
        let multiplier: TimeInterval = [1, 2, 4][min(consecutiveMisses, 2)]
        return min(intervalLocked * multiplier, 180)
    }

    /// Single entry point for (re)starting scanning after state changes:
    /// backgrounded with learned UUIDs -> continuous filtered scan;
    /// anything else -> the periodic window cycle.
    private func resumeScanningLocked() {
        guard enabledLocked, !pausedForBackground else { return }
        if appInBackground && !bindScanActive && !knownServiceUUIDs.isEmpty {
            startBackgroundScanLocked()
        } else {
            rebuildCycleTimerLocked(fireImmediately: true)
        }
    }

    /// Hold the continuous background scan (learned-UUID filter, no
    /// duplicate delivery) whose advertisements wake the app. Replaces
    /// the window cycle while backgrounded.
    private func startBackgroundScanLocked() {
        let wasActive = backgroundScanActive
        stopCycleTimerLocked()
        guard enabledLocked, !knownServiceUUIDs.isEmpty else {
            backgroundScanActive = false
            return
        }
        backgroundScanActive = true
        syncScanLocked()
        if !wasActive {
            XiaohaLog.event("后台持续扫描已启动")
        }
    }

    private func rebuildCycleTimerLocked(fireImmediately: Bool) {
        cycleTimer?.cancel()
        cycleTimer = nil
        guard enabledLocked, !pausedForBackground else { return }

        let effective = effectiveIntervalLocked
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let startDelay: DispatchTime = fireImmediately ? .now() : .now() + effective
        timer.schedule(deadline: startDelay, repeating: effective, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.beginWindowLocked()
        }
        cycleTimer = timer
        timer.resume()
    }

    private func stopCycleTimerLocked() {
        cycleTimer?.cancel()
        cycleTimer = nil
        endWindowLocked()
    }

    // MARK: - Scan windows (mirrors begin/endXiaohaWindowOnQueue)

    private func beginWindowLocked() {
        guard enabledLocked, !pausedForBackground, central.state == .poweredOn else { return }
        windowStopWork?.cancel()
        bestInWindow = nil
        windowPublishedCurrentPrefix = false
        windowProducedReading = false
        windowActive = true
        if !appInBackground {
            XiaohaLog.event("前台扫描窗口开始")
        }
        DispatchQueue.main.async { [weak self] in self?.isWindowScanning = true }
        // In iOS background, CoreBluetooth ignores AllowDuplicates; forcing a
        // fresh scan restart when scanning with explicit Service UUIDs clears
        // the peripheral dedup cache so updated SOC arrives.
        let forceRestart = appInBackground && !knownServiceUUIDs.isEmpty
        syncScanLocked(forceRestart: forceRestart)

        let stopWork = DispatchWorkItem { [weak self] in
            self?.endWindowLocked()
        }
        windowStopWork = stopWork
        // 4.0s burst window (closes immediately on bound-device hit).
        queue.asyncAfter(deadline: .now() + 4.0, execute: stopWork)
    }

    private func endWindowLocked() {
        windowStopWork?.cancel()
        windowStopWork = nil
        let wasActive = windowActive
        let bestCandidate = bestInWindow
        let publishedCurrent = windowPublishedCurrentPrefix
        let producedReading = windowProducedReading
        windowActive = false
        bestInWindow = nil
        windowPublishedCurrentPrefix = false
        DispatchQueue.main.async { [weak self] in self?.isWindowScanning = false }

        let hasExplicitBind = (boundPrefixLocked?.isEmpty == false) || (boundDeviceIDLocked?.isEmpty == false)
        var acceptedCandidate = false
        if wasActive && !hasExplicitBind && !publishedCurrent, let candidate = bestCandidate {
            let now = ProcessInfo.processInfo.systemUptime
            if shouldAcceptUnboundCandidate(candidate, now: now) {
                acceptedCandidate = true
                publishLocked(candidate)
            }
        }
        if wasActive {
            // Power backoff bookkeeping: a window that produced a reading
            // for the tracked battery clears the stretch; an empty window
            // grows it. Reschedule the cycle with the new effective
            // interval (skipped when the timer was deliberately stopped,
            // e.g. by stopCycleTimerLocked, which nils it first).
            if producedReading || publishedCurrent || acceptedCandidate {
                consecutiveMisses = 0
            } else {
                consecutiveMisses += 1
            }
            // Foreground quick-stale: with the app in front of the user,
            // two empty windows in a row mean the battery is gone — flag
            // the island stale now instead of letting it sit green until
            // its staleDate lapses. (publishLocked resets the counter on
            // any real reading.)
            if !appInBackground && !(producedReading || publishedCurrent || acceptedCandidate) {
                emptyForegroundWindows += 1
                if emptyForegroundWindows >= 2 && !foregroundStaleMarked {
                    foregroundStaleMarked = true
                    XiaohaLog.event("前台连续空扫 → 标记过期")
                    liveActivityManager.markStale()
                }
            }
            if !appInBackground {
                if producedReading || publishedCurrent || acceptedCandidate {
                    XiaohaLog.event("窗口结束：扫到 \(lastPublishedPrefix ?? "--") SOC \(lastPublishedPercent)% RSSI \(lastPublishedRssi)")
                } else {
                    XiaohaLog.event("窗口结束：未扫到（连续未扫到 \(consecutiveMisses) 次）")
                }
            }
            windowProducedReading = false
            if cycleTimer != nil && enabledLocked && !pausedForBackground && !backgroundScanActive {
                rebuildCycleTimerLocked(fireImmediately: false)
            }
        }
        syncScanLocked()
    }

    // MARK: - Publish rules (mirrors publishXiaohaReadingOnQueue et al.)

    private func publishLocked(_ reading: XiaohaBatteryReading) {
        lastPublishedPrefix = reading.devicePrefix
        lastPublishedRssi = reading.rssi
        lastPublishedPercent = reading.percent
        lastPublishedUptime = reading.observedUptime
        let publishSource: String
        if bindScanActive {
            publishSource = "绑定扫描"
        } else if appInBackground {
            publishSource = "后台"
        } else if windowActive {
            publishSource = "前台窗口"
        } else {
            publishSource = "直接"
        }
        if publishSource == "绑定扫描" {
            // Bind scan publishes every advertisement it hears; logging each
            // one floods the ring within minutes and evicts the events that
            // matter. Log only a battery's first sighting in this bind
            // session and its SOC changes.
            if bindLogPercents[reading.devicePrefix] != reading.percent {
                bindLogPercents[reading.devicePrefix] = reading.percent
                XiaohaLog.event("发布读数 \(reading.devicePrefix) SOC \(reading.percent)% RSSI \(reading.rssi)（来源：\(publishSource)）")
            }
        } else {
            XiaohaLog.event("发布读数 \(reading.devicePrefix) SOC \(reading.percent)% RSSI \(reading.rssi)（来源：\(publishSource)）")
        }
        // Single funnel for every published reading — foreground window
        // results and background advertisement wakes alike — so the Live
        // Activity update below is always reached. A successful reading
        // also clears the power-backoff stretch.
        if windowActive {
            windowProducedReading = true
        }
        consecutiveMisses = 0
        // Any real reading also clears the foreground quick-stale
        // accounting (the next push un-stales the island immediately).
        emptyForegroundWindows = 0
        foregroundStaleMarked = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastReading = reading
            self.liveActivityManager.handle(reading: reading)
        }
    }

    private func publish(_ reading: XiaohaBatteryReading) {
        queue.async { [weak self] in
            self?.publishLocked(reading)
        }
    }

    private func shouldAcceptUnboundCandidate(_ candidate: XiaohaBatteryReading, now: TimeInterval) -> Bool {
        guard let currentPrefix = lastPublishedPrefix else { return true }
        if candidate.devicePrefix == currentPrefix { return true }
        // Require strong nearby signal + either old battery absent >60s or clearly closer (+8 dB)
        guard candidate.rssi >= -72 else { return false }
        let oldMissingLongEnough = (now - lastPublishedUptime) > 60.0
        let clearlyCloser = candidate.rssi >= (lastPublishedRssi + 8)
        return oldMissingLongEnough || clearlyCloser
    }

    // MARK: - Underlying scan management

    private var currentScanFiltered = false
    private var currentScanAllowDuplicates = true

    private func syncScanLocked(forceRestart: Bool = false) {
        guard central.state == .poweredOn else { return }
        let wantScan = windowActive || bindScanActive || backgroundScanActive
        if !wantScan {
            if central.isScanning {
                central.stopScan()
            }
            currentScanFiltered = false
            currentScanAllowDuplicates = true
            return
        }
        // The continuous background scan is the wake source while the app
        // is suspended, so it must use the learned service UUIDs as the
        // filter and must not request duplicate delivery (iOS ignores
        // AllowDuplicates in the background anyway). Window and bind
        // scans keep the previous behaviour.
        let continuousBackground = backgroundScanActive && !windowActive && !bindScanActive
        // In iOS background, CoreBluetooth suspends unfiltered
        // (`withServices: nil`) scans; scan with the learned service UUIDs
        // as the filter instead. In the foreground scan unfiltered so new
        // batteries (and their UUIDs) can be discovered.
        let useFilter = continuousBackground || (appInBackground && !bindScanActive && !knownServiceUUIDs.isEmpty)
        let allowDuplicates = !continuousBackground
        if central.isScanning && !forceRestart && useFilter == currentScanFiltered && allowDuplicates == currentScanAllowDuplicates {
            return // already scanning with the right parameters
        }
        if central.isScanning {
            central.stopScan()
        }
        currentScanFiltered = useFilter
        currentScanAllowDuplicates = allowDuplicates
        central.scanForPeripherals(withServices: useFilter ? knownServiceUUIDs : nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates
        ])
    }

    private func updateBackgroundRestrictionFlagLocked() {
        let restricted = appInBackground && enabledLocked && !pausedForBackground && knownServiceUUIDs.isEmpty
        DispatchQueue.main.async { [weak self] in
            self?.isBackgroundRestricted = restricted
        }
    }

    private func publishDiscoveredLocked() {
        let sorted = bindCandidates.values.sorted { $0.rssi > $1.rssi }
        DispatchQueue.main.async { [weak self] in
            self?.discoveredBatteries = sorted
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension XiaohaScanner: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // iOS relaunched the app for a BLE event after terminating it in
        // the background. Re-adopt the restored scan: the system resumes
        // scanning with the restored services once the central powers on,
        // so mirror it as our continuous background scan and fold the
        // restored services into the learned filter set.
        let scanServices = (dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID]) ?? []
        var seen = Set(knownServiceUUIDs)
        for uuid in scanServices where seen.insert(uuid).inserted {
            knownServiceUUIDs.append(uuid)
        }
        if !scanServices.isEmpty {
            appInBackground = true
            backgroundScanActive = true
            updateBackgroundRestrictionFlagLocked()
        }
        if windowActive || bindScanActive || backgroundScanActive {
            syncScanLocked()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        XiaohaLog.event("蓝牙状态：\(Self.bluetoothStateText(state))")
        DispatchQueue.main.async { [weak self] in
            self?.bluetoothState = state
        }
        if state == .poweredOn {
            if enabledLocked && !pausedForBackground {
                resumeScanningLocked()
            }
            if bindScanActive || windowActive || backgroundScanActive {
                syncScanLocked()
            }
        } else {
            // Bluetooth is gone, so no fresh reading can arrive: flag
            // the Live Activity stale right away instead of letting it
            // present the last percent as live.
            XiaohaLog.event("蓝牙关闭 → 标记过期")
            liveActivityManager.markStale()
            backgroundScanActive = false
            stopCycleTimerLocked()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gapName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = !advName.isEmpty ? advName : gapName

        var serviceUUIDs: [CBUUID] = []
        var seen = Set<CBUUID>()
        func addUUIDs(_ list: [CBUUID]) {
            for u in list where seen.insert(u).inserted {
                serviceUUIDs.append(u)
            }
        }
        addUUIDs((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
        addUUIDs((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            addUUIDs(Array(serviceData.keys))
        }
        let serviceUUIDStrings = serviceUUIDs.map(\.uuidString)

        // Parse Xiaoha lithium battery broadcast (`HBB...SOCxxx`) whenever discovered
        guard let xh = XiaohaAdvertisementParser.parse(
            name: name,
            deviceID: peripheral.identifier.uuidString,
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: serviceUUIDStrings
        ) else { return }

        // Background dedup-bust: the continuous background scan runs
        // without duplicate delivery, so a peripheral already delivered
        // in this scan session is not re-delivered when it re-appears
        // after an absence — the tracked battery can stay "gone" to us
        // even while it broadcasts nearby. If it has been silent for
        // over a minute, use any Xiaoha wake as the trigger to restart
        // the scan (rate-limited to once a minute), clearing the dedup
        // cache so it gets delivered again. The restart must happen
        // BEFORE the stale deadline lapses, not after it — restarting
        // only once the window has passed would leave the island gray
        // in the meantime.
        if backgroundScanActive && enabledLocked {
            let now = ProcessInfo.processInfo.systemUptime
            let silence = lastPublishedUptime == 0
                ? TimeInterval.greatestFiniteMagnitude
                : now - lastPublishedUptime
            if silence > 60 && now - lastBackgroundRestartUptime >= 60 {
                lastBackgroundRestartUptime = now
                XiaohaLog.event("后台扫描重启（清压制缓存）")
                syncScanLocked(forceRestart: true)
            }
        }

        // Learn the battery's advertised service UUIDs so background scans
        // can use them as a filter (unfiltered scans are suspended in
        // background by iOS).
        let hadKnownUUIDs = !knownServiceUUIDs.isEmpty
        for u in serviceUUIDs where !knownServiceUUIDs.contains(u) {
            knownServiceUUIDs.append(u)
        }
        if !knownServiceUUIDs.isEmpty {
            updateBackgroundRestrictionFlagLocked()
            if !hadKnownUUIDs && (windowActive || bindScanActive) {
                // First UUIDs learned: restart so a background window scan
                // picks up the service filter right away.
                syncScanLocked()
            }
            if !hadKnownUUIDs && pausedForBackground {
                // UUIDs learned while paused (e.g. during a bind scan):
                // background scanning can now run with a service filter.
                pausedForBackground = false
                if enabledLocked {
                    resumeScanningLocked()
                }
            }
        }

        // Bind-scan collection: every distinct Xiaoha battery, strongest first.
        if bindScanActive {
            if let existing = bindCandidates[xh.devicePrefix] {
                if xh.rssi > existing.rssi || xh.percent != existing.percent {
                    bindCandidates[xh.devicePrefix] = xh
                }
            } else {
                bindCandidates[xh.devicePrefix] = xh
            }
            publishDiscoveredLocked()
        }

        guard enabledLocked else { return }
        if XiaohaAdvertisementParser.matchesBinding(
            xh,
            boundPrefix: boundPrefixLocked,
            boundDeviceID: boundDeviceIDLocked
        ) {
            let hasExplicitBind = (boundPrefixLocked?.isEmpty == false) || (boundDeviceIDLocked?.isEmpty == false)
            if hasExplicitBind {
                publishLocked(xh)
                if windowActive {
                    endWindowLocked()
                }
            } else if let curPrefix = lastPublishedPrefix, xh.devicePrefix == curPrefix {
                // Immediate refresh for the currently tracked battery;
                // block weaker passing scooters.
                windowPublishedCurrentPrefix = true
                publishLocked(xh)
            } else {
                if bestInWindow == nil || xh.rssi > (bestInWindow?.rssi ?? Int.min) {
                    bestInWindow = xh
                }
                if !windowActive && shouldAcceptUnboundCandidate(xh, now: xh.observedUptime) {
                    publishLocked(xh)
                }
            }
        }
    }
}

extension XiaohaScanner {
    /// Short Chinese label for a Bluetooth manager state (diagnostic log).
    static func bluetoothStateText(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "已开启"
        case .poweredOff: return "已关闭"
        case .unauthorized: return "未授权"
        case .unsupported: return "不支持"
        case .resetting: return "重置中"
        case .unknown: return "未知"
        @unknown default: return "其他(\(state.rawValue))"
        }
    }
}

// MARK: - Diagnostic log

/// In-app diagnostic log for the scan / Live Activity pipeline: a capped
/// ring of timestamped one-line events ("HH:mm:ss text"), kept in memory
/// and persisted to UserDefaults so it survives relaunches and can be
/// reviewed after the fact. Events are written from the BLE queue and
/// the main thread alike, so all access is funnelled through a private
/// serial queue.
final class XiaohaLog {
    private static let storageKey = "xiaoha.diaglog.v1"
    private static let lastDayKey = "xiaoha.diaglog.lastday"
    private static let maxEntries = 1000

    private static let queue = DispatchQueue(label: "com.xiaoha.battery.diaglog")
    private static var entries: [String] =
        UserDefaults.standard.stringArray(forKey: storageKey) ?? []

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private init() {}

    /// Append one event, stamped with the current local time. When the
    /// calendar day changes, a "—— yyyy-MM-dd ——" separator line is
    /// inserted first so overnight stretches stay attributable (entries
    /// themselves only carry a time of day).
    static func event(_ text: String) {
        queue.async {
            let now = Date()
            let today = dayFormatter.string(from: now)
            if UserDefaults.standard.string(forKey: lastDayKey) != today {
                UserDefaults.standard.set(today, forKey: lastDayKey)
                entries.append("—— \(today) ——")
            }
            let line = "\(timeFormatter.string(from: now)) \(text)"
            entries.append(line)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
            UserDefaults.standard.set(entries, forKey: storageKey)
        }
    }

    /// All retained entries, oldest first.
    static func all() -> [String] {
        queue.sync { entries }
    }

    /// Drop every retained entry (memory and persistence).
    static func clear() {
        queue.async {
            entries = []
            UserDefaults.standard.removeObject(forKey: storageKey)
            UserDefaults.standard.removeObject(forKey: lastDayKey)
        }
    }
}
