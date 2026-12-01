//
//  XiaohaLiveActivityManager.swift
//  XiaohaBattery
//
//  Owns the Xiaoha Live Activity lifecycle for the standalone app:
//  - starts the activity on the first published reading after scanning is
//    enabled (or immediately on enable when a reading already exists),
//  - updates it on subsequent readings, throttled to percent changes or
//    at most one update per 60 seconds,
//  - stamps every push with a staleDate (3x the expected scan interval,
//    clamped to 5–15 minutes) so a battery that goes silent visibly goes
//    stale instead of looking live forever; markStale() forces that
//    state immediately when Bluetooth powers off,
//  - ends it when scanning is disabled.
//
//  Everything is best-effort: if the user has Live Activities turned off
//  (system Settings or the in-app Frequent Updates permission), every call
//  fails silently and the in-app UI remains the source of truth.
//
//  The ActivityContent-based ActivityKit API requires iOS 16.2, so the
//  internal helpers are gated on that; on earlier systems (or with Live
//  Activities unavailable) all entry points are no-ops.
//

import ActivityKit
import Foundation

final class XiaohaLiveActivityManager {
    /// Fired whenever the activity starts or ends, so the UI can show
    /// whether the activity is currently on the Lock Screen / Island.
    var onActivityStateChange: ((Bool) -> Void)?

    /// Supplies the expected interval between readings, so each push can
    /// carry a staleDate proportional to how often fresh data is due.
    var staleIntervalProvider: (() -> TimeInterval)?

    private var hasActivity = false
    private var lastState: XiaohaBatteryAttributes.ContentState?
    private var lastUpdateAt: Date = .distantPast
    /// When the currently displayed content goes stale; a fresh reading
    /// arriving at or past this point always pushes, throttle or not.
    private var nextStaleAt: Date = .distantPast

    // MARK: - Public entry points (safe to call on any iOS 16.x)

    /// Feed a newly published reading into the Live Activity.
    func handle(reading: XiaohaBatteryReading) {
        if #available(iOS 16.2, *) {
            handleAvailable(reading)
        }
    }

    /// End the activity (scanning disabled).
    func end() {
        if #available(iOS 16.2, *) {
            endAvailable()
        } else {
            setActive(false)
            lastState = nil
            lastUpdateAt = .distantPast
            nextStaleAt = .distantPast
        }
    }

    /// Force the activity stale right now (e.g. Bluetooth powered off):
    /// the last pushed state stays on screen but renders as stale.
    func markStale() {
        if #available(iOS 16.2, *) {
            markStaleAvailable()
        }
    }

    // MARK: - iOS 16.2+ implementation

    @available(iOS 16.2, *)
    private func handleAvailable(_ reading: XiaohaBatteryReading) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = XiaohaBatteryAttributes.ContentState(
            percent: reading.percent,
            devicePrefix: reading.devicePrefix,
            rssi: reading.rssi,
            updatedAt: reading.observedAt
        )
        // The activity goes stale after 3 missed reading cycles, but
        // never sooner than 5 minutes or later than 15.
        let staleIn = min(max(staleIntervalProvider?() ?? 300, 300), 900)
        let staleDate = reading.observedAt.addingTimeInterval(staleIn)
        let content = ActivityContent(state: state, staleDate: staleDate)

        if let activity = Activity<XiaohaBatteryAttributes>.activities.first {
            setActive(true)
            let percentChanged = lastState?.percent != reading.percent
            let throttleElapsed = Date().timeIntervalSince(lastUpdateAt) >= 60
            // A reading that arrives once the displayed content is stale
            // (or about to be) must always push, so freshness recovers
            // immediately instead of waiting out the throttle.
            let staleDue = Date() >= nextStaleAt
            guard percentChanged || throttleElapsed || staleDue else { return }
            lastState = state
            lastUpdateAt = Date()
            nextStaleAt = staleDate
            Task {
                await activity.update(content)
            }
        } else {
            do {
                _ = try Activity.request(
                    attributes: XiaohaBatteryAttributes(label: "小哈锂电"),
                    content: content,
                    pushType: nil
                )
                lastState = state
                lastUpdateAt = Date()
                nextStaleAt = staleDate
                setActive(true)
            } catch {
                // Live Activities disabled or limit reached — fail silently.
                setActive(false)
            }
        }
    }

    @available(iOS 16.2, *)
    private func markStaleAvailable() {
        guard let activity = Activity<XiaohaBatteryAttributes>.activities.first,
              let state = lastState else { return }
        let content = ActivityContent(state: state, staleDate: Date())
        nextStaleAt = Date()
        Task {
            await activity.update(content)
        }
    }

    @available(iOS 16.2, *)
    private func endAvailable() {
        let activities = Activity<XiaohaBatteryAttributes>.activities
        if !activities.isEmpty {
            Task {
                for activity in activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        setActive(false)
        lastState = nil
        lastUpdateAt = .distantPast
        nextStaleAt = .distantPast
    }

    private func setActive(_ active: Bool) {
        guard hasActivity != active else { return }
        hasActivity = active
        onActivityStateChange?(active)
    }
}
