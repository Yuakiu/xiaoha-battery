//
//  XiaohaBatteryWidgets.swift
//  XiaohaBatteryWidgets
//
//  Widget extension hosting the Xiaoha Live Activity: Lock Screen
//  presentation + Dynamic Island. The attributes type
//  (XiaohaBatteryAttributes) is shared with the app target.
//

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct XiaohaBatteryWidgets: WidgetBundle {
    var body: some Widget {
        XiaohaLiveActivityWidget()
    }
}

// MARK: - Live Activity

@available(iOS 16.1, *)
struct XiaohaLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: XiaohaBatteryAttributes.self) { context in
            // Lock Screen / banner presentation
            XiaohaLockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.cyan)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("小哈")
                            .font(.headline)
                            .foregroundStyle(.cyan)
                        Text(context.state.devicePrefix)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.percent)%")
                        .font(.title.weight(.bold).monospacedDigit())
                        .foregroundStyle(percentColor(percent: context.state.percent, isStale: activityIsStale(context)))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        if activityIsStale(context) {
                            Text("最后更新 \(context.state.updatedAt, format: .dateTime.hour().minute())")
                        } else {
                            Label("RSSI \(context.state.rssi) dBm", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            Text("更新于 \(context.state.updatedAt, format: .dateTime.hour().minute())")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            } compactLeading: {
                // Style 0 keeps just the battery glyph (the "小哈" text is
                // gone, so the pill stays narrow); style 1 leaves the
                // leading side empty so only the percent shows.
                if context.state.compactStyle == 0 {
                    Image(systemName: "bolt.batteryblock")
                        .font(.system(size: context.state.compactIconSize, weight: .semibold))
                        .foregroundStyle(.cyan)
                }
            } compactTrailing: {
                Text("\(context.state.percent)")
                    .font(.system(size: context.state.compactFontSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(percentColor(percent: context.state.percent, isStale: activityIsStale(context)))
            } minimal: {
                Image(systemName: batterySymbolName(for: context.state.percent))
                    .foregroundStyle(percentColor(percent: context.state.percent, isStale: activityIsStale(context)))
            }
            .keylineTint(.cyan)
        }
    }
}

// MARK: - Lock Screen presentation

@available(iOS 16.1, *)
private struct XiaohaLockScreenView: View {
    let context: ActivityViewContext<XiaohaBatteryAttributes>

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: batterySymbolName(for: context.state.percent))
                .font(.title2)
                .foregroundStyle(percentColor(percent: context.state.percent, isStale: activityIsStale(context)))
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 3) {
                Text("小哈 \(context.state.percent)%")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.cyan)
                Text(context.state.devicePrefix)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                Text("\(context.state.percent)%")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(percentColor(percent: context.state.percent, isStale: activityIsStale(context)))
                Text("RSSI \(context.state.rssi) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if activityIsStale(context) {
                    Text("最后更新 \(context.state.updatedAt, format: .dateTime.hour().minute())")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(context.state.updatedAt, format: .dateTime.hour().minute())
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
    }
}

// MARK: - Helpers

/// Percent readouts (and the battery glyphs) render green while the
/// activity is live, red when live but under 20%, and gray once
/// ActivityKit reports the activity stale.
private func percentColor(percent: Int, isStale: Bool) -> Color {
    if isStale { return .secondary }
    return percent < 20 ? .red : .green
}

/// `ActivityViewContext.isStale` requires iOS 16.2 in app extensions,
/// while this widget supports 16.1 — gate it and treat 16.1 as never stale.
@available(iOS 16.1, *)
private func activityIsStale(_ context: ActivityViewContext<XiaohaBatteryAttributes>) -> Bool {
    if #available(iOS 16.2, *) {
        return context.isStale
    }
    return false
}

/// SF Symbol battery glyph roughly matching the charge level.
private func batterySymbolName(for percent: Int) -> String {
    switch percent {
    case 88...100: return "battery.100"
    case 63..<88: return "battery.75"
    case 38..<63: return "battery.50"
    case 13..<38: return "battery.25"
    default: return "battery.0"
    }
}
