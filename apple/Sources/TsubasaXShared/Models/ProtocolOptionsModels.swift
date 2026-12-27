import Foundation

// Aligns 1:1 with core/profile/ssot.go AppProtocolOptions (#15/#18/#19).
public struct TsubasaProtocolOptions: Codable, Sendable, Equatable {
    public var paths: Int?
    public var hop: String?
    public var fec: Bool?
    public var fecMinRedundancy: Int?
    public var fecResidualTarget: Double?
    public var harq: Bool?
    public var udpOverStream: Bool?
    public var maxRate: String?
    public var connWindow: UInt64?
    public var mtu: Int?
    public var http3Downgrade: Bool?
    public var rests: Bool?
    public var fallbackTimeout: String?
    public var noTailRepair: Bool?
    public var autotune: String?

    enum CodingKeys: String, CodingKey {
        case paths
        case hop
        case fec
        case fecMinRedundancy = "fec_min_redundancy"
        case fecResidualTarget = "fec_residual_target"
        case harq
        case udpOverStream = "udp_over_stream"
        case maxRate = "max_rate"
        case connWindow = "conn_window"
        case mtu
        case http3Downgrade = "http3_downgrade"
        case rests
        case fallbackTimeout = "fallback_timeout"
        case noTailRepair = "no_tail_repair"
        case autotune
    }

    public init(
        paths: Int? = nil,
        hop: String? = nil,
        fec: Bool? = nil,
        fecMinRedundancy: Int? = nil,
        fecResidualTarget: Double? = nil,
        harq: Bool? = nil,
        udpOverStream: Bool? = nil,
        maxRate: String? = nil,
        connWindow: UInt64? = nil,
        mtu: Int? = nil,
        http3Downgrade: Bool? = nil,
        rests: Bool? = nil,
        fallbackTimeout: String? = nil,
        noTailRepair: Bool? = nil,
        autotune: String? = nil
    ) {
        self.paths = paths
        self.hop = hop
        self.fec = fec
        self.fecMinRedundancy = fecMinRedundancy
        self.fecResidualTarget = fecResidualTarget
        self.harq = harq
        self.udpOverStream = udpOverStream
        self.maxRate = maxRate
        self.connWindow = connWindow
        self.mtu = mtu
        self.http3Downgrade = http3Downgrade
        self.rests = rests
        self.fallbackTimeout = fallbackTimeout
        self.noTailRepair = noTailRepair
        self.autotune = autotune
    }

    public var isEmpty: Bool {
        normalized() == nil
    }

    public func normalized() -> TsubasaProtocolOptions? {
        let copy = TsubasaProtocolOptions(
            paths: paths.flatMap { $0 > 0 ? $0 : nil },
            hop: Self.nonEmptyTrimmed(hop),
            fec: fec,
            fecMinRedundancy: fecMinRedundancy.flatMap { $0 > 0 ? $0 : nil },
            fecResidualTarget: fecResidualTarget.flatMap { $0 > 0 && $0.isFinite ? $0 : nil },
            harq: harq,
            udpOverStream: udpOverStream,
            maxRate: Self.nonEmptyTrimmed(maxRate),
            connWindow: connWindow.flatMap { $0 > 0 ? $0 : nil },
            mtu: mtu.flatMap { $0 > 0 ? $0 : nil },
            http3Downgrade: http3Downgrade,
            rests: rests,
            fallbackTimeout: Self.nonEmptyTrimmed(fallbackTimeout),
            noTailRepair: noTailRepair,
            autotune: Self.nonEmptyTrimmed(autotune)
        )
        let hasAny = copy.paths != nil
            || copy.hop != nil
            || copy.fec != nil
            || copy.fecMinRedundancy != nil
            || copy.fecResidualTarget != nil
            || copy.harq != nil
            || copy.udpOverStream != nil
            || copy.maxRate != nil
            || copy.connWindow != nil
            || copy.mtu != nil
            || copy.http3Downgrade != nil
            || copy.rests != nil
            || copy.fallbackTimeout != nil
            || copy.noTailRepair != nil
            || copy.autotune != nil
        return hasAny ? copy : nil
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
