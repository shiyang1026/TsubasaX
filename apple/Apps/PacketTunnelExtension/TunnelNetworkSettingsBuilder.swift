import Foundation
import NetworkExtension
import TsubasaXShared

#if canImport(Libtsubasax)
import Libtsubasax

enum TunnelNetworkSettingsBuilder {
    private struct RouteEntry {
        let address: String
        let prefix: Int32
        let mask: String
    }

    private struct FallbackIPv4 {
        let address: String
        let mask: String
        let cidr: IPv4CIDR?
    }

    static func build(
        options: any LibtsubasaxTunOptionsProtocol,
        metadata: SharedRuntimeMetadata
    ) throws -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let effectiveMTU = metadata.conservativeMTU
            ? Int(TsubasaXConstants.conservativeTunMTU)
            : max(Int(TsubasaXConstants.conservativeTunMTU), Int(options.getMTU()))
        settings.mtu = NSNumber(value: effectiveMTU)

        settings.ipv4Settings = buildIPv4Settings(options: options, metadata: metadata)
        settings.ipv6Settings = buildIPv6Settings(options: options, metadata: metadata)

        let rawDNSServers = try collectStrings(options.getDNSServerAddress())
        let dnsServers = metadata.enableIPv6
            ? rawDNSServers
            : rawDNSServers.filter { !IPv4CIDR.isIPv6Literal($0) }
        let dnsSettings = NEDNSSettings(
            servers: dnsServers.isEmpty ? [fallbackTunIPv4DNS(metadata: metadata)] : dnsServers
        )
        dnsSettings.matchDomains = [""]
        settings.dnsSettings = dnsSettings

        if options.isHTTPProxyEnabled() {
            let proxy = NEProxySettings()
            let server = NEProxyServer(
                address: options.getHTTPProxyServer(),
                port: Int(options.getHTTPProxyServerPort())
            )
            proxy.httpEnabled = true
            proxy.httpServer = server
            proxy.httpsEnabled = true
            proxy.httpsServer = server
            settings.proxySettings = proxy
        }
        return settings
    }

    private static func buildIPv4Settings(
        options: any LibtsubasaxTunOptionsProtocol,
        metadata: SharedRuntimeMetadata
    ) -> NEIPv4Settings {
        let prefixes = collectPrefixes(options.getInet4Address())
        let addresses = prefixes.map(\.address)
        let masks = prefixes.map(\.mask)
        let fallbackV4 = fallbackTunIPv4AddressAndMask(metadata: metadata)
        let ipv4 = NEIPv4Settings(
            addresses: addresses.isEmpty ? [fallbackV4.address] : addresses,
            subnetMasks: masks.isEmpty ? [fallbackV4.mask] : masks
        )

        var tunSubnets: [IPv4CIDR] = []
        for item in prefixes {
            if let cidr = IPv4CIDR.parse("\(item.address)/\(item.prefix)") {
                tunSubnets.append(cidr)
            }
        }
        if tunSubnets.isEmpty, let fallbackCIDR = fallbackV4.cidr {
            tunSubnets.append(fallbackCIDR)
        }

        if options.getAutoRoute() {
            let rangeRoutes = collectPrefixes(options.getInet4RouteRange()).map {
                NEIPv4Route(destinationAddress: $0.address, subnetMask: $0.mask)
            }
            ipv4.includedRoutes = rangeRoutes.isEmpty ? [NEIPv4Route.default()] : rangeRoutes

            var rawExcluded: [IPv4CIDR] = []
            if !metadata.includeAllNetworks {
                rawExcluded.append(
                    contentsOf: IPv4RoutePlanner.excludedPrivateRoutes(
                        excludingTunSubnets: tunSubnets,
                        includeMeshSubnet: metadata.meshEnabled
                    )
                )
            }
            for host in metadata.serverHosts {
                let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
                if let hostIP = IPv4CIDR.parseIPv4(trimmed) {
                    rawExcluded.append(IPv4CIDR(network: hostIP, prefixLength: 32))
                }
            }
            for item in collectPrefixes(options.getInet4RouteExcludeAddress()) {
                if let cidr = IPv4CIDR.parse("\(item.address)/\(item.prefix)") {
                    rawExcluded.append(cidr)
                }
            }
            ipv4.excludedRoutes = IPv4RoutePlanner.sanitizeExcludedRoutes(rawExcluded).map {
                NEIPv4Route(destinationAddress: $0.addressString, subnetMask: $0.subnetMaskString)
            }
        }
        return ipv4
    }

    private static func buildIPv6Settings(
        options: any LibtsubasaxTunOptionsProtocol,
        metadata: SharedRuntimeMetadata
    ) -> NEIPv6Settings {
        if metadata.enableIPv6 {
            let prefixes = collectPrefixes(options.getInet6Address())
            let addresses = prefixes.map(\.address)
            let lengths = prefixes.map { NSNumber(value: $0.prefix) }
            let fallbackV6 = parseIPv6AddressPrefix(metadata.tunIPv6)
            let ipv6 = NEIPv6Settings(
                addresses: addresses.isEmpty ? [fallbackV6.0] : addresses,
                networkPrefixLengths: lengths.isEmpty ? [NSNumber(value: fallbackV6.1)] : lengths
            )
            if options.getAutoRoute() {
                let routes = collectPrefixes(options.getInet6RouteRange()).map {
                    NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.prefix))
                }
                ipv6.includedRoutes = routes.isEmpty ? [NEIPv6Route.default()] : routes
                var rawExcluded = collectPrefixes(options.getInet6RouteExcludeAddress()).compactMap {
                    IPv6RouteSpec(address: $0.address, prefixLength: Int($0.prefix))
                }
                for host in metadata.serverHosts {
                    if let spec = IPv6RouteSpec(address: host, prefixLength: 128) {
                        rawExcluded.append(spec)
                    }
                }
                ipv6.excludedRoutes = IPv6RoutePlanner.sanitizeExcludedRoutes(rawExcluded).map {
                    NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.prefixLength))
                }
            }
            return ipv6
        }

        // Claim IPv6 default route into utun when IPv6 is disabled so sing-box rejects IPv6 in <1 ms
        // instead of leaking over physical Wi-Fi/cellular interfaces or stalling Happy Eyeballs.
        // Do not exclude fc00::/7 because utun's own ULA address lives inside fc00::/7.
        let (tunV6Addr, tunV6Prefix) = parseIPv6AddressPrefix(metadata.tunIPv6)
        let ipv6 = NEIPv6Settings(
            addresses: [tunV6Addr],
            networkPrefixLengths: [NSNumber(value: tunV6Prefix)]
        )
        ipv6.includedRoutes = [NEIPv6Route.default()]
        var rawExcluded = IPv6RoutePlanner.defaultDisabledIPv6ExcludedRoutes
        for host in metadata.serverHosts {
            if let spec = IPv6RouteSpec(address: host, prefixLength: 128) {
                rawExcluded.append(spec)
            }
        }
        ipv6.excludedRoutes = IPv6RoutePlanner.sanitizeExcludedRoutes(rawExcluded).map {
            NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.prefixLength))
        }
        return ipv6
    }

    private static func fallbackTunIPv4AddressAndMask(metadata: SharedRuntimeMetadata) -> FallbackIPv4 {
        let raw = metadata.tunIPv4.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2,
           let parsedIP = IPv4CIDR.parseIPv4(String(parts[0])),
           let prefix = Int(parts[1]),
           (1...32).contains(prefix)
        {
            return FallbackIPv4(
                address: String(parts[0]),
                mask: IPv4CIDR.prefixToMask(prefix),
                cidr: IPv4CIDR(network: parsedIP, prefixLength: prefix)
            )
        }
        let defaultParts = TsubasaXConstants.defaultTunIPv4.split(separator: "/", omittingEmptySubsequences: false)
        let defaultIP = defaultParts.first.map(String.init) ?? "172.19.0.1"
        let defaultPrefix = defaultParts.count == 2 ? (Int(defaultParts[1]) ?? 30) : 30
        let defaultCIDR = IPv4CIDR.parseIPv4(defaultIP).map { IPv4CIDR(network: $0, prefixLength: defaultPrefix) }
        return FallbackIPv4(
            address: defaultIP,
            mask: IPv4CIDR.prefixToMask(defaultPrefix),
            cidr: defaultCIDR
        )
    }

    private static func fallbackTunIPv4DNS(metadata: SharedRuntimeMetadata) -> String {
        let fallback = fallbackTunIPv4AddressAndMask(metadata: metadata)
        if let parsed = IPv4CIDR.parseIPv4(fallback.address), parsed < UInt32.max {
            return IPv4CIDR.formatIPv4(parsed + 1)
        }
        return TsubasaXConstants.defaultTunIPv4DNS
    }

    private static func parseIPv6AddressPrefix(_ cidr: String) -> (String, Int) {
        let trimmed = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2,
           let prefix = Int(parts[1]),
           (1...128).contains(prefix),
           IPv4CIDR.isIPv6Literal(String(parts[0]))
        {
            return (String(parts[0]), prefix)
        }
        let defaultParts = TsubasaXConstants.defaultTunIPv6.split(separator: "/", omittingEmptySubsequences: false)
        let defaultIP = defaultParts.first.map(String.init) ?? "fdfe:dcba:9876::1"
        let defaultPrefix = defaultParts.count == 2 ? (Int(defaultParts[1]) ?? 126) : 126
        return (defaultIP, defaultPrefix)
    }

    private static func collectPrefixes(_ iterator: (any LibtsubasaxRoutePrefixIteratorProtocol)?) -> [RouteEntry] {
        guard let iterator else { return [] }
        var out: [RouteEntry] = []
        while iterator.hasNext() {
            if let item = iterator.next() {
                out.append(RouteEntry(address: item.address(), prefix: item.prefix(), mask: item.mask()))
            }
        }
        return out
    }

    private static func collectStrings(_ iterator: (any LibtsubasaxStringIteratorProtocol)?) -> [String] {
        guard let iterator else { return [] }
        var out: [String] = []
        while iterator.hasNext() {
            out.append(iterator.next())
        }
        return out
    }
}
#endif
