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
            let clamped = min(max(intervalSec, 15), 60)
            if clamped != intervalSec { intervalSec = clamped }
            defaults.set(clamped, forKey: Keys.interval)
            applySettings()
        }
    }
    @Published private(set) var boundPrefix: String?
    @Published private(set) var boundDeviceID: String?

    private enum Keys {
        static let enabled = "xiaoha.enabled"
        static let interval = "xiaoha.scanIntervalSec"
        static let boundPrefix = "xiaoha.boundPrefix"
        static let boundDeviceID = "xiaoha.boundDeviceID"
    }

    private let defaults = UserDefaults.standard

    // MARK: - CoreBluetooth / scanner state (touched only on `queue`)

    private let queue = DispatchQueue(label: "com.wxrjxb.xiaoha-battery.ble")
    private var central: CBCentralManager!

    private var windowActive = false
    private var pausedForBackground = false
    private var appInBackground = false
    private var bindScanActive = false

    private var knownServiceUUIDs: [CBUUID] = []
    private var bestInWindow: XiaohaBatteryReading?
    private var windowPublishedCurrentPrefix = false

    private var lastPublishedPrefix: String?
    private var lastPublishedRssi: Int = Int.min
    private var lastPublishedUptime: TimeInterval = 0

    private var cycleTimer: DispatchSourceTimer?
    private var windowStopWork: DispatchWorkItem?

    private var bindCandidates: [String: XiaohaBatteryReading] = [:]

    private let liveActivityManager = XiaohaLiveActivityManager()

    // MARK: - Init

    override init() {
        let storedInterval = defaults.object(forKey: Keys.interval) as? Int ?? 20
        intervalSec = min(max(storedInterval, 15), 60)
        xiaohaEnabled = defaults.bool(forKey: Keys.enabled)
        boundPrefix = defaults.string(forKey: Keys.boundPrefix)
        boundDeviceID = defaults.string(forKey: Keys.boundDeviceID)
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true
        ])
        liveActivityManager.onActivityStateChange = { [weak self] active in
            DispatchQueue.main.async {
                self?.liveActivityActive = active
            }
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
            self.enabledLocked = enabled
            if !enabled || bindingChanged {
                self.lastPublishedPrefix = nil
                self.lastPublishedRssi = Int.min
                self.lastPublishedUptime = 0
                self.windowPublishedCurrentPrefix = false
            }
            self.updateBackgroundRestrictionFlagLocked()
            if enabled && !self.pausedForBackground {
                self.rebuildCycleTimerLocked(fireImmediately: true)
            } else {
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
            // stays on screen; with learned UUIDs the cycle keeps running
            // with a service filter.
            let pause = inBackground && self.knownServiceUUIDs.isEmpty
            let prevPaused = self.pausedForBackground
            let bgChanged = self.appInBackground != inBackground
            self.appInBackground = inBackground
            self.pausedForBackground = pause
            self.updateBackgroundRestrictionFlagLocked()

            if pause {
                self.stopCycleTimerLocked()
            } else if self.enabledLocked && (prevPaused || self.cycleTimer == nil) {
                self.rebuildCycleTimerLocked(fireImmediately: true)
            } else if bgChanged {
                if !inBackground && self.enabledLocked {
                    self.beginWindowLocked()
                } else {
                    self.syncScanLocked()
                }
            } else if self.windowActive {
                self.syncScanLocked()
            }
        }
    }

    // MARK: - Cycle timer (mirrors rebuildXiaohaCycleTimerOnQueue)

    private func rebuildCycleTimerLocked(fireImmediately: Bool) {
        cycleTimer?.cancel()
        cycleTimer = nil
        guard enabledLocked, !pausedForBackground else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let startDelay: DispatchTime = fireImmediately ? .now() : .now() + intervalLocked
        timer.schedule(deadline: startDelay, repeating: intervalLocked, leeway: .seconds(1))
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
        windowActive = true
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
        windowActive = false
        bestInWindow = nil
        windowPublishedCurrentPrefix = false
        DispatchQueue.main.async { [weak self] in self?.isWindowScanning = false }

        let hasExplicitBind = (boundPrefixLocked?.isEmpty == false) || (boundDeviceIDLocked?.isEmpty == false)
        if wasActive && !hasExplicitBind && !publishedCurrent, let candidate = bestCandidate {
            let now = ProcessInfo.processInfo.systemUptime
            if shouldAcceptUnboundCandidate(candidate, now: now) {
                publishLocked(candidate)
            }
        }
        syncScanLocked()
    }

    // MARK: - Publish rules (mirrors publishXiaohaReadingOnQueue et al.)

    private func publishLocked(_ reading: XiaohaBatteryReading) {
        lastPublishedPrefix = reading.devicePrefix
        lastPublishedRssi = reading.rssi
        lastPublishedUptime = reading.observedUptime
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

    private func syncScanLocked(forceRestart: Bool = false) {
        guard central.state == .poweredOn else { return }
        let wantScan = windowActive || bindScanActive
        if !wantScan {
            if central.isScanning {
                central.stopScan()
            }
            currentScanFiltered = false
            return
        }
        // In iOS background, CoreBluetooth suspends unfiltered
        // (`withServices: nil`) scans; scan with the learned service UUIDs
        // as the filter instead. In the foreground scan unfiltered so new
        // batteries (and their UUIDs) can be discovered.
        let useFilter = appInBackground && !bindScanActive && !knownServiceUUIDs.isEmpty
        if central.isScanning && !forceRestart && useFilter == currentScanFiltered {
            return // already scanning with the right filter
        }
        if central.isScanning {
            central.stopScan()
        }
        currentScanFiltered = useFilter
        central.scanForPeripherals(withServices: useFilter ? knownServiceUUIDs : nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true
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
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        DispatchQueue.main.async { [weak self] in
            self?.bluetoothState = state
        }
        if state == .poweredOn {
            if enabledLocked && !pausedForBackground {
                rebuildCycleTimerLocked(fireImmediately: true)
            }
            if bindScanActive || windowActive {
                syncScanLocked()
            }
        } else {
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
                // the background cycle can now run filtered.
                pausedForBackground = false
                if enabledLocked {
                    rebuildCycleTimerLocked(fireImmediately: true)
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
