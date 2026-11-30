//
//  XiaohaAdvertisementParser.swift
//  XiaohaBattery
//
//  Extracted from NinebotDash v1.5.0 by zyfzsi (https://github.com/zyfzsi/NinebotDash),
//  file: Sources/NinebotDashCore/Battery/XiaohaAdvertisementParser.swift.
//  The parser and `matchesBinding` below are copied verbatim from the original project;
//  `XiaohaBatteryReading` is extracted from Sources/NinebotDashCore/Battery/BatteryTelemetry.swift.
//  NinebotDash is licensed under the GNU General Public License v3.0 (GPLv3);
//  this file is therefore also distributed under GPLv3. See the LICENSE file.
//

import Foundation

/// Parses Xiaoha lithium battery BLE advertisements whose local name starts with `HBB`
/// and ends with `SOC0XX` / `SOC100` (e.g. `HBB1000000001SOC046` -> 46%, `...SOC051` -> 51%).
public enum XiaohaAdvertisementParser {
    public static func parse(
        name: String,
        deviceID: String,
        rssi: Int,
        advertisedServiceUUIDs: [String] = [],
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> XiaohaBatteryReading? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return nil }
        let upper = trimmed.uppercased()
        guard upper.hasPrefix("HBB") else { return nil }

        guard let socRange = upper.range(of: "SOC", options: .backwards) else { return nil }
        // Prefix before SOC must at least contain "HBB"
        guard socRange.lowerBound >= upper.index(upper.startIndex, offsetBy: 3) else { return nil }

        let digitsSub = upper[socRange.upperBound...]
        guard digitsSub.count == 2 || digitsSub.count == 3,
              digitsSub.allSatisfy({ $0.isASCII && $0.isNumber }),
              let pct = Int(digitsSub),
              (0...100).contains(pct) else {
            return nil
        }

        let rawPrefix = String(upper[..<socRange.lowerBound])
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        guard rawPrefix.hasPrefix("HBB") else { return nil }

        return XiaohaBatteryReading(
            percent: pct,
            devicePrefix: rawPrefix,
            rawName: trimmed,
            deviceID: deviceID,
            rssi: rssi,
            advertisedServiceUUIDs: advertisedServiceUUIDs,
            observedAt: now,
            observedUptime: uptime
        )
    }

    /// Returns true if `reading` matches the user's optional bound Xiaoha battery.
    /// If neither `boundPrefix` nor `boundDeviceID` is configured, all valid Xiaoha broadcasts match.
    public static func matchesBinding(
        _ reading: XiaohaBatteryReading,
        boundPrefix: String?,
        boundDeviceID: String?
    ) -> Bool {
        let p = boundPrefix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let d = boundDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        if p.isEmpty && d.isEmpty {
            return true
        }
        if !p.isEmpty && reading.devicePrefix.uppercased() == p {
            return true
        }
        if !d.isEmpty && reading.deviceID.uppercased() == d {
            return true
        }
        return false
    }
}

/// Parsed Xiaoha lithium battery BLE broadcast sample (e.g. `HBB1000000001SOC046`).
/// Extracted verbatim from NinebotDash's BatteryTelemetry.swift.
public struct XiaohaBatteryReading: Sendable, Equatable {
    public let percent: Int
    public let devicePrefix: String
    public let rawName: String
    public let deviceID: String
    public let rssi: Int
    public let advertisedServiceUUIDs: [String]
    public let observedAt: Date
    public let observedUptime: TimeInterval

    public init(
        percent: Int,
        devicePrefix: String,
        rawName: String,
        deviceID: String,
        rssi: Int,
        advertisedServiceUUIDs: [String] = [],
        observedAt: Date = Date(),
        observedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.percent = min(max(percent, 0), 100)
        self.devicePrefix = devicePrefix
        self.rawName = rawName
        self.deviceID = deviceID
        self.rssi = rssi
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.observedAt = observedAt
        self.observedUptime = observedUptime
    }
}
