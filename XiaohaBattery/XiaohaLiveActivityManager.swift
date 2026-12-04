//
//  XiaohaLiveActivityManager.swift
//  XiaohaBattery
//
//  Owns the Xiaoha Live Activity lifecycle for the standalone app:
//  - starts the activity on the first published reading after scanning is
//    enabled (or immediately on enable when a reading already exists),
//  - updates it on subsequent readings, throttled to percent changes or
//    at most one update per 60 seconds,
//  - stamps every push with a staleDate supplied by staleIntervalProvider
//    (foreground: 1.5x the base scan interval, 90–300 seconds; background:
//    3x, 300–600 seconds, so a parked battery with unchanged charge does
//    not false-stale) so a battery that goes silent visibly goes stale
//    instead of looking live forever; markStale() forces that state
//    immediately when Bluetooth powers off or the foreground scan misses
//    repeatedly,
//  - detects activities the user swiped away on the Lock Screen via
//    activityState, ends those leftovers with immediate dismissal (so
//    they don't linger in the notification list), and lets the next
//    published reading start a fresh activity,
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
import UIKit

final class XiaohaLiveActivityManager {
    /// Fired whenever the activity starts or ends, so the UI can show
    /// whether the activity is currently on the Lock Screen / Island.
    var onActivityStateChange: ((Bool) -> Void)?

    /// Supplies the expected interval between readings, so each push can
    /// carry a staleDate proportional to how often fresh data is due.
    var staleIntervalProvider: (() -> TimeInterval)?

    /// Supplies the user's compact Dynamic Island style (0 = icon +
    /// percent, 1 = percent only), stamped into every pushed state.
    var compactStyleProvider: (() -> Int)?

    /// Supplies the user's compact icon / number point sizes, stamped
    /// into every pushed state alongside the style.
    var compactSizeProvider: (() -> (icon: Double, font: Double))?

    private var hasActivity = false
    private var lastState: XiaohaBatteryAttributes.ContentState?
    private var lastUpdateAt: Date = .distantPast
    /// When the currently displayed content goes stale; a fresh reading
    /// arriving at or past this point always pushes, throttle or not.
    private var nextStaleAt: Date = .distantPast
    /// Whether the activityState dismissal observer has been launched.
    private var observerStarted = false
    /// Whether a background Activity.request skip has already been
    /// logged; reset on the next successful request or push so each
    /// run of consecutive skips logs only its first occurrence.
    private var loggedBackgroundSkip = false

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

    /// Re-push the current state with the latest compact style after the
    /// user changes the setting, so the island restyles immediately
    /// instead of waiting for the next reading.
    func refreshAppearance() {
        if #available(iOS 16.2, *) {
            refreshAppearanceAvailable()
        }
    }

    // MARK: - iOS 16.2+ implementation

    @available(iOS 16.2, *)
    private func handleAvailable(_ reading: XiaohaBatteryReading) {
        ensureActivityObserver()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let sizes = compactSizeProvider?() ?? (icon: 10, font: 11)
        let state = XiaohaBatteryAttributes.ContentState(
            percent: reading.percent,
            devicePrefix: reading.devicePrefix,
            rssi: reading.rssi,
            updatedAt: reading.observedAt,
            compactStyle: compactStyleProvider?() ?? 0,
            compactIconSize: sizes.icon,
            compactFontSize: sizes.font
        )
        // The provider returns the final stale window (1.5x the base
        // scan interval, pre-clamped to 90–300s); keep it within sane
        // bounds here as a backstop.
        let staleIn = min(max(staleIntervalProvider?() ?? 180, 60), 900)
        let staleDate = reading.observedAt.addingTimeInterval(staleIn)
        let content = ActivityContent(state: state, staleDate: staleDate)

        if let activity = usableActivity() {
            setActive(true)
            let percentChanged = lastState?.percent != reading.percent
            let styleChanged = lastState?.compactStyle != state.compactStyle
                || lastState?.compactIconSize != state.compactIconSize
                || lastState?.compactFontSize != state.compactFontSize
            let throttleElapsed = Date().timeIntervalSince(lastUpdateAt) >= 60
            // A reading that arrives once the displayed content is stale
            // (or about to be) must always push, so freshness recovers
            // immediately instead of waiting out the throttle.
            let staleDue = Date() >= nextStaleAt
            guard percentChanged || styleChanged || throttleElapsed || staleDue else { return }
            lastState = state
            lastUpdateAt = Date()
            nextStaleAt = staleDate
            loggedBackgroundSkip = false
            XiaohaLog.event("推送 percent=\(reading.percent) stale=\(Int(staleIn))s")
            Task {
                await activity.update(content)
            }
        } else {
            // No usable activity — clear out any dismissed/ended
            // leftovers, then request a fresh one below.
            endLeftoverActivities()
            // iOS refuses Activity.request while the app is not in the
            // foreground ("Target is not foreground"), so don't even
            // try from the background: the next reading that arrives
            // with the app active requests the activity instead. Log
            // only the first of a run of consecutive skips.
            if UIApplication.shared.applicationState != .active {
                if !loggedBackgroundSkip {
                    loggedBackgroundSkip = true
                    XiaohaLog.event("后台跳过启动灵动岛（系统限制）")
                }
                return
            }
            do {
                _ = try Activity.request(
                    attributes: XiaohaBatteryAttributes(label: "小哈锂电"),
                    content: content,
                    pushType: nil
                )
                lastState = state
                lastUpdateAt = Date()
                nextStaleAt = staleDate
                loggedBackgroundSkip = false
                XiaohaLog.event("推送 percent=\(reading.percent) stale=\(Int(staleIn))s")
                XiaohaLog.event("灵动岛已启动")
                setActive(true)
            } catch {
                // Live Activities disabled or limit reached — fail silently.
                XiaohaLog.event("灵动岛启动失败：\(error.localizedDescription)")
                setActive(false)
            }
        }
    }

    @available(iOS 16.2, *)
    private func refreshAppearanceAvailable() {
        guard let activity = usableActivity(), var state = lastState else { return }
        let style = compactStyleProvider?() ?? 0
        let sizes = compactSizeProvider?() ?? (icon: 10, font: 11)
        guard state.compactStyle != style
            || state.compactIconSize != sizes.icon
            || state.compactFontSize != sizes.font else { return }
        state.compactStyle = style
        state.compactIconSize = sizes.icon
        state.compactFontSize = sizes.font
        lastState = state
        lastUpdateAt = Date()
        // Keep the existing freshness deadline; if it already passed, the
        // content is stale anyway, so a short grace keeps the restyle
        // from racing the stale rendering.
        let staleDate = nextStaleAt > Date() ? nextStaleAt : Date().addingTimeInterval(60)
        let content = ActivityContent(state: state, staleDate: staleDate)
        XiaohaLog.event("灵动岛样式切换：\(style == 0 ? "图标+电量" : "只显电量")")
        Task {
            await activity.update(content)
        }
    }

    @available(iOS 16.2, *)
    private func markStaleAvailable() {
        ensureActivityObserver()
        guard let activity = usableActivity(),
              let state = lastState else { return }
        let content = ActivityContent(state: state, staleDate: Date())
        nextStaleAt = Date()
        XiaohaLog.event("已标记过期（变灰）")
        Task {
            await activity.update(content)
        }
    }

    @available(iOS 16.2, *)
    private func endAvailable() {
        ensureActivityObserver()
        let activities = Activity<XiaohaBatteryAttributes>.activities
        if !activities.isEmpty {
            XiaohaLog.event("灵动岛结束")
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

    // MARK: - Activity lookup, cleanup, and dismissal observation

    /// The first activity that can still be shown and updated. An
    /// activity the user swiped away on the Lock Screen is .dismissed
    /// (and an already-finished one is .ended) yet can linger in the
    /// activities array; updating such an activity is invisible, so it
    /// must never be treated as the live one. A stale activity (iOS 17+)
    /// still counts as usable: a fresh update revives it.
    @available(iOS 16.2, *)
    private func usableActivity() -> Activity<XiaohaBatteryAttributes>? {
        Activity<XiaohaBatteryAttributes>.activities.first {
            $0.activityState != .ended && $0.activityState != .dismissed
        }
    }

    /// End every dismissed/ended leftover that is not the usable
    /// activity, so dead activities don't pile up in the notification
    /// list after the user swipes one away.
    @available(iOS 16.2, *)
    private func endLeftoverActivities() {
        let usable = usableActivity()
        let leftovers = Activity<XiaohaBatteryAttributes>.activities.filter {
            $0 !== usable && ($0.activityState == .ended || $0.activityState == .dismissed)
        }
        guard !leftovers.isEmpty else { return }
        Task {
            for activity in leftovers {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Watch for the user dismissing the activity (Lock Screen swipe):
    /// end it for real and reset the push bookkeeping, so the next
    /// published reading requests a fresh activity instead of updating
    /// a dead one, and the in-app indicator stops claiming one is live.
    @available(iOS 16.2, *)
    private func ensureActivityObserver() {
        guard !observerStarted else { return }
        observerStarted = true
        Task {
            for await activity in Activity<XiaohaBatteryAttributes>.activityUpdates {
                Task {
                    for await state in activity.activityStateUpdates {
                        guard state == .dismissed || state == .ended else { continue }
                        XiaohaLog.event("检测到灵动岛被划掉/结束，已清理")
                        await activity.end(nil, dismissalPolicy: .immediate)
                        if usableActivity() == nil {
                            lastState = nil
                            lastUpdateAt = .distantPast
                            nextStaleAt = .distantPast
                            setActive(false)
                        }
                    }
                }
            }
        }
    }

    private func setActive(_ active: Bool) {
        guard hasActivity != active else { return }
        hasActivity = active
        onActivityStateChange?(active)
    }
}
