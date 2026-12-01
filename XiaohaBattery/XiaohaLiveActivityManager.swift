//
//  XiaohaLiveActivityManager.swift
//  XiaohaBattery
//
//  Owns the Xiaoha Live Activity lifecycle for the standalone app:
//  - starts the activity on the first published reading after scanning is
//    enabled (or immediately on enable when a reading already exists),
//  - updates it on subsequent readings, throttled to percent changes or
//    at most one update per 60 seconds,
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

    private var hasActivity = false
    private var lastPercent: Int?
    private var lastUpdateAt: Date = .distantPast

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
            lastPercent = nil
            lastUpdateAt = .distantPast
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
        let content = ActivityContent(state: state, staleDate: nil)

        if let activity = Activity<XiaohaBatteryAttributes>.activities.first {
            setActive(true)
            let percentChanged = lastPercent != reading.percent
            let stale = Date().timeIntervalSince(lastUpdateAt) >= 60
            guard percentChanged || stale else { return }
            lastPercent = reading.percent
            lastUpdateAt = Date()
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
                lastPercent = reading.percent
                lastUpdateAt = Date()
                setActive(true)
            } catch {
                // Live Activities disabled or limit reached — fail silently.
                setActive(false)
            }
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
        lastPercent = nil
        lastUpdateAt = .distantPast
    }

    private func setActive(_ active: Bool) {
        guard hasActivity != active else { return }
        hasActivity = active
        onActivityStateChange?(active)
    }
}
