//
//  XiaohaBatteryAttributes.swift
//  XiaohaBattery
//
//  Live Activity attributes shared between the app target and the
//  XiaohaBatteryWidgets extension target (this file is a member of both
//  targets — see project.pbxproj). The ContentState mirrors the fields of
//  a XiaohaBatteryReading that the Lock Screen / Dynamic Island present.
//

import ActivityKit
import Foundation

@available(iOS 16.1, *)
struct XiaohaBatteryAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// Battery charge percent (0...100).
        var percent: Int
        /// Bound/tracked battery prefix, e.g. "HBB8903313215".
        var devicePrefix: String
        /// RSSI of the advertisement that produced this state, in dBm.
        var rssi: Int
        /// When the reading was observed.
        var updatedAt: Date
    }

    /// Static label shown with the activity.
    var label: String = "小哈锂电"
}
