import Foundation
import SwiftUI

enum BroadcastTheme {
    static let bgRoot = Color(red: 0.067, green: 0.078, blue: 0.098)
    static let bgPanel = Color(red: 0.098, green: 0.114, blue: 0.145)
    static let bgControl = Color(red: 0.145, green: 0.176, blue: 0.227)
    static let border = Color(red: 0.200, green: 0.239, blue: 0.302)
    static let accentCyan = Color(red: 0.180, green: 0.690, blue: 0.941)
    static let tallyRed = Color(red: 0.920, green: 0.160, blue: 0.160)
    static let afGreen = Color(red: 0.255, green: 0.960, blue: 0.510)
    static let amber = Color(red: 0.950, green: 0.680, blue: 0.180)

    static func formatDuration(_ totalSec: Double) -> String {
        let secs = max(0, Int(totalSec))
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    static func badgeColor(for state: ConnectionState) -> Color {
        switch state {
        case .connected:    return Color(red: 0.14, green: 0.82, blue: 0.42)
        case .simulated:    return amber
        case .connecting:   return Color(red: 0.95, green: 0.82, blue: 0.22)
        case .disconnected: return Color(red: 0.85, green: 0.25, blue: 0.25)
        }
    }

    static func badgeColor(for bleState: BleConnectionState) -> Color {
        switch bleState {
        case .connected:    return Color(red: 0.14, green: 0.82, blue: 0.42)
        case .scanning, .connecting: return accentCyan
        case .disconnected: return Color.gray
        case .unavailable:  return tallyRed
        }
    }
}
