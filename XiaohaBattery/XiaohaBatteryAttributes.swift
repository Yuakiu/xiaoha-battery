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
        /// Compact Dynamic Island style chosen in the app:
        /// 0 = icon + percent, 1 = percent only.
        var compactStyle: Int = 0
        /// Compact leading icon point size (user-adjustable, 8...16).
        var compactIconSize: Double = 10
        /// Compact trailing number point size (user-adjustable, 9...16).
        var compactFontSize: Double = 11

        init(percent: Int, devicePrefix: String, rssi: Int, updatedAt: Date, compactStyle: Int = 0, compactIconSize: Double = 10, compactFontSize: Double = 11) {
            self.percent = percent
            self.devicePrefix = devicePrefix
            self.rssi = rssi
            self.updatedAt = updatedAt
            self.compactStyle = compactStyle
            self.compactIconSize = compactIconSize
            self.compactFontSize = compactFontSize
        }

        private enum CodingKeys: String, CodingKey {
            case percent, devicePrefix, rssi, updatedAt, compactStyle, compactIconSize, compactFontSize
        }

        /// Tolerant decode: states written by app versions predating
        /// compactStyle have no such key and fall back to style 0.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            percent = try container.decode(Int.self, forKey: .percent)
            devicePrefix = try container.decode(String.self, forKey: .devicePrefix)
            rssi = try container.decode(Int.self, forKey: .rssi)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            compactStyle = try container.decodeIfPresent(Int.self, forKey: .compactStyle) ?? 0
            compactIconSize = try container.decodeIfPresent(Double.self, forKey: .compactIconSize) ?? 10
            compactFontSize = try container.decodeIfPresent(Double.self, forKey: .compactFontSize) ?? 11
        }
    }

    /// Static label shown with the activity.
    var label: String = "小哈锂电"
}
