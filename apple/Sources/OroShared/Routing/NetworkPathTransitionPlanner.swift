import Foundation

public enum NetworkPathAvailability: Sendable, Equatable {
    case satisfied
    case requiresConnection
    case unsatisfied
}

public struct NetworkInterfaceCandidate: Sendable, Equatable {
    public let name: String
    public let index: Int32
    public let isPhysical: Bool

    public init(name: String, index: Int32, isPhysical: Bool) {
        self.name = name
        self.index = index
        self.isPhysical = isPhysical
    }
}

public struct NetworkPathSnapshot: Sendable, Equatable {
    public let availability: NetworkPathAvailability
    public let interfaces: [NetworkInterfaceCandidate]
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(
        availability: NetworkPathAvailability,
        interfaces: [NetworkInterfaceCandidate],
        isExpensive: Bool,
        isConstrained: Bool
    ) {
        self.availability = availability
        self.interfaces = interfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

public struct ResolvedDefaultInterface: Sendable, Equatable {
    public let interfaceName: String
    public let interfaceIndex: Int32
    public let isExpensive: Bool
    public let isConstrained: Bool

    public static let none = ResolvedDefaultInterface(
        interfaceName: "",
        interfaceIndex: -1,
        isExpensive: false,
        isConstrained: false
    )

    public init(
        interfaceName: String,
        interfaceIndex: Int32,
        isExpensive: Bool,
        isConstrained: Bool
    ) {
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    public var isAvailable: Bool {
        !interfaceName.isEmpty && interfaceIndex > 0
    }

    public var signature: String {
        "\(isAvailable)|\(interfaceName)|\(interfaceIndex)|\(isExpensive)|\(isConstrained)"
    }
}

public enum PathDispatchMode: Sendable, Equatable {
    case ignore
    case immediate
    case debounced(milliseconds: Int)
}

public struct NetworkPathTransitionPlanner: Sendable {
    public let debounceMilliseconds: Int

    private(set) var hasDispatched = false
    private(set) var lastDispatched: ResolvedDefaultInterface = .none

    public init(debounceMilliseconds: Int = 400) {
        self.debounceMilliseconds = max(0, debounceMilliseconds)
    }

    public static func resolve(
        _ snapshot: NetworkPathSnapshot,
        indexLookup: (String) -> Int32
    ) -> ResolvedDefaultInterface {
        // Match sing-box-for-apple: treat .requiresConnection (on-demand cellular wake-up)
        // as usable so Wi-Fi -> Cellular handoffs do not force sing-box into NetworkPause.
        guard snapshot.availability != .unsatisfied, let candidate = snapshot.interfaces.first(where: { iface in
            iface.isPhysical && !iface.name.isEmpty && !iface.name.hasPrefix("utun") && iface.name != "lo0"
        }) else {
            return .none
        }
        let resolvedIndex = candidate.index > 0 ? candidate.index : indexLookup(candidate.name)
        guard resolvedIndex > 0 else {
            return .none
        }
        return ResolvedDefaultInterface(
            interfaceName: candidate.name,
            interfaceIndex: resolvedIndex,
            isExpensive: snapshot.isExpensive,
            isConstrained: snapshot.isConstrained
        )
    }

    public func planDispatch(for resolved: ResolvedDefaultInterface) -> PathDispatchMode {
        if hasDispatched, resolved.signature == lastDispatched.signature {
            return .ignore
        }
        if !hasDispatched {
            return .immediate
        }
        // Recover immediately from offline/paused state or update attributes on the same physical link.
        if !lastDispatched.isAvailable, resolved.isAvailable {
            return .immediate
        }
        if lastDispatched.isAvailable,
           resolved.isAvailable,
           lastDispatched.interfaceName == resolved.interfaceName,
           lastDispatched.interfaceIndex == resolved.interfaceIndex
        {
            return .immediate
        }
        return debounceMilliseconds > 0 ? .debounced(milliseconds: debounceMilliseconds) : .immediate
    }

    @discardableResult
    public mutating func commit(_ resolved: ResolvedDefaultInterface) -> Bool {
        if hasDispatched, resolved.signature == lastDispatched.signature {
            return false
        }
        hasDispatched = true
        lastDispatched = resolved
        return true
    }

    public mutating func reset() {
        hasDispatched = false
        lastDispatched = .none
    }
}
