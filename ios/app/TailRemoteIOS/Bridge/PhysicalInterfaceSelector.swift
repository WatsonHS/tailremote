import Foundation
import Network

/// Pure, unit-testable snapshot of iOS Network.framework path monitors used to choose the
/// authoritative physical interface (`en0` on Wi-Fi, `pdp_ip0`/`pdp_ip1` on Cellular) for
/// `tsnet` UDP `IP_BOUND_IF` binding even when a third-party proxy VPN (`utun*`) is active.
struct PhysicalInterfaceEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case wifi
        case cellular
    }

    let name: String
    let kind: Kind
}

struct NetworkInterfaceSnapshot: Equatable, Sendable {
    let defaultPathSatisfied: Bool
    let defaultUsesWifi: Bool
    let defaultUsesCellular: Bool
    /// Non-tunnel physical interfaces reported by the default NWPathMonitor in OS route priority order.
    let defaultPhysicalInterfaces: [PhysicalInterfaceEntry]

    let wifiMonitorKnown: Bool
    let wifiMonitorSatisfied: Bool
    let wifiMonitorInterface: String?

    let cellularMonitorKnown: Bool
    let cellularMonitorSatisfied: Bool
    let cellularMonitorInterface: String?

    static func isIgnoredInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.isEmpty
            || lower.hasPrefix("utun")
            || lower.hasPrefix("lo")
            || lower.hasPrefix("awdl")
            || lower.hasPrefix("llw")
            || lower.hasPrefix("ipsec")
            || lower.hasPrefix("anpi")
    }

    static func physicalEntries(from path: NWPath) -> [PhysicalInterfaceEntry] {
        var result: [PhysicalInterfaceEntry] = []
        var seen: Set<String> = []
        for iface in path.availableInterfaces {
            guard !isIgnoredInterfaceName(iface.name), !seen.contains(iface.name) else { continue }
            switch iface.type {
            case .wifi:
                seen.insert(iface.name)
                result.append(PhysicalInterfaceEntry(name: iface.name, kind: .wifi))
            case .cellular:
                seen.insert(iface.name)
                result.append(PhysicalInterfaceEntry(name: iface.name, kind: .cellular))
            default:
                continue
            }
        }
        return result
    }
}

struct PhysicalInterfaceSelection: Equatable, Sendable {
    let selectedInterface: String?
    let wifiAvailable: Bool
    let cellularAvailable: Bool
    let wifiInterface: String?
    let cellularInterface: String?
    let needsCellularKeepAwake: Bool
    let shouldClearSmartFailover: Bool
}

enum PhysicalInterfaceSelector {
    static func select(
        snapshot: NetworkInterfaceSnapshot,
        linkPolicy: NetworkLinkPolicy,
        directUDPBypassProxy: Bool,
        smartFailoverActive: Bool
    ) -> PhysicalInterfaceSelection {
        let defaultWifi = snapshot.defaultPhysicalInterfaces.first(where: { $0.kind == .wifi })?.name
        let defaultCell = snapshot.defaultPhysicalInterfaces.first(where: { $0.kind == .cellular })?.name

        let sanitizedWifiMonitorIf = snapshot.wifiMonitorInterface.flatMap {
            NetworkInterfaceSnapshot.isIgnoredInterfaceName($0) ? nil : $0
        }
        let sanitizedCellMonitorIf = snapshot.cellularMonitorInterface.flatMap {
            NetworkInterfaceSnapshot.isIgnoredInterfaceName($0) ? nil : $0
        }

        // Dedicated NWPathMonitor(requiredInterfaceType: .wifi) is authoritative for physical Wi-Fi
        // liveness even when a third-party proxy VPN (utun) keeps the default path satisfied and
        // transiently retains a stale en0 entry during Wi-Fi teardown.
        let wifiAvailable: Bool
        if snapshot.wifiMonitorKnown {
            wifiAvailable = snapshot.wifiMonitorSatisfied
        } else {
            wifiAvailable = snapshot.defaultPathSatisfied && (defaultWifi != nil)
        }
        let wifiIf: String? = wifiAvailable ? (sanitizedWifiMonitorIf ?? defaultWifi) : nil

        let cellularAvailable: Bool
        if snapshot.cellularMonitorKnown {
            cellularAvailable = snapshot.cellularMonitorSatisfied || (snapshot.defaultPathSatisfied && defaultCell != nil)
        } else {
            cellularAvailable = snapshot.defaultPathSatisfied && (defaultCell != nil)
        }
        let cellIf: String? = cellularAvailable ? (sanitizedCellMonitorIf ?? defaultCell ?? "pdp_ip0") : nil

        let clearFailover = !wifiAvailable && smartFailoverActive
        let effectiveFailover = smartFailoverActive && !clearFailover
        let wantsForcedCellular = (linkPolicy == .forceCellular || effectiveFailover) && directUDPBypassProxy

        if wantsForcedCellular, cellularAvailable, let cell = cellIf {
            return PhysicalInterfaceSelection(
                selectedInterface: cell,
                wifiAvailable: wifiAvailable,
                cellularAvailable: cellularAvailable,
                wifiInterface: wifiIf,
                cellularInterface: cellIf,
                needsCellularKeepAwake: wifiAvailable,
                shouldClearSmartFailover: clearFailover
            )
        }

        // When both Wi-Fi and Cellular appear available, check whether iOS has actively demoted Wi-Fi
        // (e.g. Wi-Fi Assist or dead upstream router where default path uses Cellular or ranks Cellular first).
        if wifiAvailable, let wifi = wifiIf {
            let systemDemotedWifiToCellular = snapshot.defaultPathSatisfied
                && cellularAvailable
                && (
                    (snapshot.defaultUsesCellular && !snapshot.defaultUsesWifi)
                        || (snapshot.defaultPhysicalInterfaces.first?.kind == .cellular && snapshot.defaultUsesCellular)
                )
            if systemDemotedWifiToCellular, let cell = cellIf {
                return PhysicalInterfaceSelection(
                    selectedInterface: cell,
                    wifiAvailable: wifiAvailable,
                    cellularAvailable: cellularAvailable,
                    wifiInterface: wifiIf,
                    cellularInterface: cellIf,
                    needsCellularKeepAwake: false,
                    shouldClearSmartFailover: clearFailover
                )
            }
            return PhysicalInterfaceSelection(
                selectedInterface: wifi,
                wifiAvailable: wifiAvailable,
                cellularAvailable: cellularAvailable,
                wifiInterface: wifiIf,
                cellularInterface: cellIf,
                needsCellularKeepAwake: false,
                shouldClearSmartFailover: clearFailover
            )
        }

        if cellularAvailable, let cell = cellIf {
            return PhysicalInterfaceSelection(
                selectedInterface: cell,
                wifiAvailable: false,
                cellularAvailable: true,
                wifiInterface: nil,
                cellularInterface: cellIf,
                needsCellularKeepAwake: false,
                shouldClearSmartFailover: clearFailover
            )
        }

        return PhysicalInterfaceSelection(
            selectedInterface: nil,
            wifiAvailable: false,
            cellularAvailable: false,
            wifiInterface: nil,
            cellularInterface: nil,
            needsCellularKeepAwake: false,
            shouldClearSmartFailover: clearFailover
        )
    }
}
