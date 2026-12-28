import Foundation

public struct PendingNodePSKDerivation: Sendable, Equatable {
    public let nodeID: UUID
    public let passwordToDerive: String?
    public let viaPasswordToDerive: String?

    public init(nodeID: UUID, passwordToDerive: String?, viaPasswordToDerive: String?) {
        self.nodeID = nodeID
        self.passwordToDerive = passwordToDerive
        self.viaPasswordToDerive = viaPasswordToDerive
    }
}

public struct DerivedNodePSKUpdate: Sendable, Equatable {
    public let nodeID: UUID
    public let derivedPSK: String?
    public let derivedViaPSK: String?

    public init(nodeID: UUID, derivedPSK: String?, derivedViaPSK: String?) {
        self.nodeID = nodeID
        self.derivedPSK = derivedPSK
        self.derivedViaPSK = derivedViaPSK
    }
}

public enum NodePSKDerivationPlanner {
    public static func planMissingDerivations(
        nodes: [TsubasaNode],
        readPassword: (UUID) -> String?,
        readViaPassword: (UUID) -> String?
    ) throws -> [PendingNodePSKDerivation] {
        var missing: [PendingNodePSKDerivation] = []
        for node in nodes where node.enabled {
            let transport = node.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard transport != "tcp" else { continue }

            let needsPSK = node.derivedPSK.isEmpty
            let via = (readViaPassword(node.id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let needsViaPSK = !via.isEmpty && node.derivedViaPSK.isEmpty
            guard needsPSK || needsViaPSK else { continue }

            var passwordToDerive: String?
            if needsPSK {
                guard let pw = readPassword(node.id), !pw.isEmpty else {
                    throw ProfileGeneratorError.missingDerivedPSK(node.name)
                }
                passwordToDerive = pw
            }
            missing.append(
                PendingNodePSKDerivation(
                    nodeID: node.id,
                    passwordToDerive: passwordToDerive,
                    viaPasswordToDerive: needsViaPSK ? via : nil
                )
            )
        }
        return missing
    }

    public static func deriveAll(
        pending: [PendingNodePSKDerivation],
        derive: (String) throws -> String
    ) throws -> [DerivedNodePSKUpdate] {
        var cache: [String: String] = [:]
        func deriveCached(_ secret: String?) throws -> String? {
            guard let secret else { return nil }
            if let hit = cache[secret] { return hit }
            let computed = try derive(secret)
            cache[secret] = computed
            return computed
        }
        return try pending.map { item in
            try DerivedNodePSKUpdate(
                nodeID: item.nodeID,
                derivedPSK: deriveCached(item.passwordToDerive),
                derivedViaPSK: deriveCached(item.viaPasswordToDerive)
            )
        }
    }

    public static func apply(_ updates: [DerivedNodePSKUpdate], to nodes: inout [TsubasaNode]) {
        for update in updates {
            guard let idx = nodes.firstIndex(where: { $0.id == update.nodeID }) else { continue }
            if let psk = update.derivedPSK {
                nodes[idx].derivedPSK = psk
            }
            if let viaPSK = update.derivedViaPSK {
                nodes[idx].derivedViaPSK = viaPSK
            }
        }
    }
}
