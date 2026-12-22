import Darwin
import Foundation
import Network
import NetworkExtension
import OroShared
import OSLog

#if canImport(Liboro)
import Liboro

private final class SendableErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    func store(_ error: Error?) {
        lock.lock()
        stored = error
        lock.unlock()
    }

    func load() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class PlatformInterfaceAdapter: NSObject, LiboroPlatformInterfaceProtocol, @unchecked Sendable {
    private weak var provider: NEPacketTunnelProvider?
    private let metadata: SharedRuntimeMetadata
    private let logBuffer: OroLogRingBuffer
    private let logger = OroLogging.logger(category: "PlatformInterface")
    private let monitorQueue = DispatchQueue(label: "ai.allreal.oroproxy.path-monitor", qos: .utility)

    private let stateLock = NSLock()
    private var nwMonitor: NWPathMonitor?
    private var defaultPathObservation: NSKeyValueObservation?
    private var activeListener: (any LiboroInterfaceUpdateListenerProtocol)?
    private var debounceWorkItem: DispatchWorkItem?
    private var lastPathSignature = ""
    private var currentExpensiveInterfaceName: String?

    init(
        provider: NEPacketTunnelProvider,
        metadata: SharedRuntimeMetadata,
        logBuffer: OroLogRingBuffer
    ) {
        self.provider = provider
        self.metadata = metadata
        self.logBuffer = logBuffer
    }

    func usePlatformAutoDetectInterfaceControl() -> Bool {
        false
    }

    func autoDetectInterfaceControl(_: Int32) throws {}

    func underNetworkExtension() -> Bool {
        true
    }

    func includeAllNetworks() -> Bool {
        metadata.includeAllNetworks
    }

    func clearDNSCache() {
        // Re-applying tunnel settings is handled by provider.reasserting only when needed.
    }

    func writeLog(_ level: Int32, message: String?) {
        let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let levelName = mapCoreLogLevel(level)
        logBuffer.append(
            level: levelName,
            component: "oro-core",
            event: "core_log",
            message: text
        )
        let redacted = OroLogging.redactText(text)
        switch level {
        case ...2:
            logger.error("\(redacted, privacy: .public)")
        case 3:
            logger.warning("\(redacted, privacy: .public)")
        case 4:
            logger.info("\(redacted, privacy: .public)")
        default:
            logger.debug("\(redacted, privacy: .public)")
        }
    }

    func getInterfaces() throws -> any LiboroNetworkInterfaceIteratorProtocol {
        stateLock.lock()
        let expensiveName = currentExpensiveInterfaceName
        stateLock.unlock()
        return NetworkInterfaceListIterator(
            SystemInterfaceEnumerator.enumerate(expensiveInterfaceName: expensiveName)
        )
    }

    func openTun(_ options: (any LiboroTunOptionsProtocol)?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let provider else {
            throw makeAdapterError(code: 2001, message: "PacketTunnelProvider 不可用")
        }
        guard let options else {
            throw makeAdapterError(code: 2002, message: "TUN 配置参数为空")
        }

        let settings = try buildTunnelSettings(options: options)
        let semaphore = DispatchSemaphore(value: 0)
        let errorBox = SendableErrorBox()

        provider.setTunnelNetworkSettings(settings) { error in
            errorBox.store(error)
            semaphore.signal()
        }

        let waitResult = semaphore.wait(timeout: .now() + 10)
        if waitResult == .timedOut {
            throw makeAdapterError(code: 2003, message: "应用系统网络配置超时")
        }
        if let applyError = errorBox.load() {
            throw applyError
        }

        var tunFD = LiboroGetTunnelFileDescriptor()
        if tunFD < 0 {
            // Fallback to KVC only when the utun FD sits beyond the standard scan ceiling.
            if let kvcFD = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, kvcFD >= 0 {
                tunFD = kvcFD
            }
        }
        guard tunFD >= 0 else {
            throw makeAdapterError(code: 2004, message: "无法获取 utun 文件描述符")
        }

        ret0_?.pointee = tunFD
        logBuffer.append(
            level: "info",
            component: "packet-tunnel",
            event: "tun_opened",
            message: "已打开 utun 虚拟网卡",
            context: [
                "fd": "\(tunFD)",
                "mtu": "\(settings.mtu?.intValue ?? 0)",
                "ipv6": "\(metadata.enableIPv6)",
            ]
        )
    }

    func startDefaultInterfaceMonitor(_ listener: (any LiboroInterfaceUpdateListenerProtocol)?) throws {
        stateLock.lock()
        activeListener = listener
        stateLock.unlock()

        // Exclude .other interfaces so the tunnel's own utun interface does not shadow physical path changes.
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
        monitor.pathUpdateHandler = { [weak self] path in
            self?.schedulePathEvaluation(path: path)
        }
        monitor.start(queue: monitorQueue)

        stateLock.lock()
        nwMonitor?.cancel()
        nwMonitor = monitor
        stateLock.unlock()

        if let provider {
            let obs = provider.observe(\.defaultPath, options: [.new]) { [weak self] _, _ in
                self?.monitorQueue.async {
                    guard let self else { return }
                    stateLock.lock()
                    let current = nwMonitor?.currentPath
                    stateLock.unlock()
                    if let current {
                        schedulePathEvaluation(path: current)
                    }
                }
            }
            stateLock.lock()
            defaultPathObservation?.invalidate()
            defaultPathObservation = obs
            stateLock.unlock()
        }
    }

    func closeDefaultInterfaceMonitor(_: (any LiboroInterfaceUpdateListenerProtocol)?) throws {
        stopPathMonitors()
    }
}

extension PlatformInterfaceAdapter {
    func stopPathMonitors() {
        stateLock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        nwMonitor?.cancel()
        nwMonitor = nil
        defaultPathObservation?.invalidate()
        defaultPathObservation = nil
        activeListener = nil
        lastPathSignature = ""
        stateLock.unlock()
    }

    func refreshPathNow(onUnchanged: (@Sendable () -> Void)? = nil) {
        monitorQueue.async { [weak self] in
            guard let self else { return }
            stateLock.lock()
            let current = nwMonitor?.currentPath
            stateLock.unlock()
            guard let current else {
                onUnchanged?()
                return
            }
            let changed = dispatchPathUpdate(path: current)
            if !changed {
                onUnchanged?()
            }
        }
    }

    private func schedulePathEvaluation(path: NWPath) {
        stateLock.lock()
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.dispatchPathUpdate(path: path)
        }
        debounceWorkItem = item
        stateLock.unlock()
        // 400 ms debounce collapses Wi-Fi edge flapping and prevents repeated ML-KEM handshakes.
        monitorQueue.asyncAfter(deadline: .now() + .milliseconds(400), execute: item)
    }

    @discardableResult
    private func dispatchPathUpdate(path: NWPath) -> Bool {
        let providerStatus = provider?.defaultPath?.status
        let linkSatisfied = path.status == .satisfied && providerStatus != .unsatisfied
        let physical = path.availableInterfaces.first { iface in
            iface.type != .loopback && iface.type != .other && !iface.name.hasPrefix("utun")
        }
        let ifaceName = linkSatisfied ? (physical?.name ?? "") : ""
        let rawIndex = ifaceName.isEmpty ? UInt32(0) : if_nametoindex(ifaceName)
        let ifaceIndex: Int32 = rawIndex == 0 ? -1 : Int32(clamping: rawIndex)
        let effectiveName = ifaceIndex == -1 ? "" : ifaceName
        let signature = "\(linkSatisfied)|\(effectiveName)|\(ifaceIndex)|\(path.isExpensive)|\(path.isConstrained)"

        stateLock.lock()
        let prev = lastPathSignature
        lastPathSignature = signature
        currentExpensiveInterfaceName = path.isExpensive ? effectiveName : nil
        let listener = activeListener
        stateLock.unlock()

        guard signature != prev, let listener else { return false }

        logBuffer.append(
            level: "info",
            component: "packet-tunnel",
            event: "default_interface_changed",
            message: "底层网络路径已变更",
            context: [
                "interface": effectiveName.isEmpty ? "none" : effectiveName,
                "index": "\(ifaceIndex)",
                "expensive": "\(path.isExpensive)",
                "constrained": "\(path.isConstrained)",
            ]
        )
        listener.updateDefaultInterface(
            effectiveName,
            interfaceIndex: ifaceIndex,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
        return true
    }

    private func buildTunnelSettings(options: any LiboroTunOptionsProtocol) throws -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let effectiveMTU = metadata.conservativeMTU
            ? Int(OroConstants.conservativeTunMTU)
            : max(Int(OroConstants.conservativeTunMTU), Int(options.getMTU()))
        settings.mtu = NSNumber(value: effectiveMTU)

        settings.ipv4Settings = buildIPv4Settings(options: options)
        settings.ipv6Settings = buildIPv6Settings(options: options)

        let rawDNSServers = collectStrings(try options.getDNSServerAddress())
        let dnsServers = metadata.enableIPv6
            ? rawDNSServers
            : rawDNSServers.filter { !IPv4CIDR.isIPv6Literal($0) }
        let dnsSettings = NEDNSSettings(
            servers: dnsServers.isEmpty ? [fallbackTunIPv4DNS()] : dnsServers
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

    private func buildIPv4Settings(options: any LiboroTunOptionsProtocol) -> NEIPv4Settings {
        let prefixes = collectPrefixes(options.getInet4Address())
        let addresses = prefixes.map(\.address)
        let masks = prefixes.map(\.mask)
        let fallbackV4 = fallbackTunIPv4AddressAndMask()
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

        if options.getAutoRoute() {
            let rangeRoutes = collectPrefixes(options.getInet4RouteRange()).map {
                NEIPv4Route(destinationAddress: $0.address, subnetMask: $0.mask)
            }
            ipv4.includedRoutes = rangeRoutes.isEmpty ? [NEIPv4Route.default()] : rangeRoutes

            var excluded: [NEIPv4Route] = []
            if !metadata.includeAllNetworks {
                let privateRoutes = IPv4RoutePlanner.excludedPrivateRoutes(excludingTunSubnets: tunSubnets)
                excluded.append(contentsOf: privateRoutes.map {
                    NEIPv4Route(destinationAddress: $0.addressString, subnetMask: $0.subnetMaskString)
                })
            }
            for host in metadata.serverHosts where IPv4CIDR.isIPv4Literal(host) {
                excluded.append(NEIPv4Route(destinationAddress: host, subnetMask: "255.255.255.255"))
            }
            let extraExcluded = collectPrefixes(options.getInet4RouteExcludeAddress())
            for item in extraExcluded {
                excluded.append(NEIPv4Route(destinationAddress: item.address, subnetMask: item.mask))
            }
            ipv4.excludedRoutes = excluded
        }
        return ipv4
    }

    private func buildIPv6Settings(options: any LiboroTunOptionsProtocol) -> NEIPv6Settings {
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
                var excluded = collectPrefixes(options.getInet6RouteExcludeAddress()).map {
                    NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.prefix))
                }
                for host in metadata.serverHosts where IPv4CIDR.isIPv6Literal(host) {
                    excluded.append(NEIPv6Route(destinationAddress: host, networkPrefixLength: NSNumber(value: 128)))
                }
                ipv6.excludedRoutes = excluded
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
        var excluded: [NEIPv6Route] = [
            NEIPv6Route(destinationAddress: "::1", networkPrefixLength: NSNumber(value: 128)),
            NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: NSNumber(value: 10)),
        ]
        for host in metadata.serverHosts where IPv4CIDR.isIPv6Literal(host) {
            excluded.append(NEIPv6Route(destinationAddress: host, networkPrefixLength: NSNumber(value: 128)))
        }
        ipv6.excludedRoutes = excluded
        return ipv6
    }

    private func fallbackTunIPv4AddressAndMask() -> (address: String, mask: String) {
        let raw = metadata.tunIPv4.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(separator: "/")
        if parts.count == 2,
           IPv4CIDR.isIPv4Literal(String(parts[0])),
           let prefix = Int(parts[1]),
           (1...32).contains(prefix)
        {
            return (String(parts[0]), IPv4CIDR.prefixToMask(prefix))
        }
        let defaultParts = OroConstants.defaultTunIPv4.split(separator: "/")
        let defaultIP = defaultParts.first.map(String.init) ?? "172.19.0.1"
        let defaultPrefix = defaultParts.count == 2 ? (Int(defaultParts[1]) ?? 30) : 30
        return (defaultIP, IPv4CIDR.prefixToMask(defaultPrefix))
    }

    private func fallbackTunIPv4DNS() -> String {
        let (addr, _) = fallbackTunIPv4AddressAndMask()
        if let parsed = IPv4CIDR.parseIPv4(addr), parsed < UInt32.max {
            return IPv4CIDR.formatIPv4(parsed + 1)
        }
        return OroConstants.defaultTunIPv4DNS
    }

    private func parseIPv6AddressPrefix(_ cidr: String) -> (String, Int) {
        let trimmed = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        if parts.count == 2,
           let prefix = Int(parts[1]),
           (1...128).contains(prefix),
           IPv4CIDR.isIPv6Literal(String(parts[0]))
        {
            return (String(parts[0]), prefix)
        }
        let defaultParts = OroConstants.defaultTunIPv6.split(separator: "/")
        let defaultIP = defaultParts.first.map(String.init) ?? "fdfe:dcba:9876::1"
        let defaultPrefix = defaultParts.count == 2 ? (Int(defaultParts[1]) ?? 126) : 126
        return (defaultIP, defaultPrefix)
    }

    private struct RouteEntry {
        let address: String
        let prefix: Int32
        let mask: String
    }

    private func collectPrefixes(_ iterator: (any LiboroRoutePrefixIteratorProtocol)?) -> [RouteEntry] {
        guard let iterator else { return [] }
        var out: [RouteEntry] = []
        while iterator.hasNext() {
            if let item = iterator.next() {
                out.append(RouteEntry(address: item.address(), prefix: item.prefix(), mask: item.mask()))
            }
        }
        return out
    }

    private func collectStrings(_ iterator: (any LiboroStringIteratorProtocol)?) -> [String] {
        guard let iterator else { return [] }
        var out: [String] = []
        while iterator.hasNext() {
            out.append(iterator.next())
        }
        return out
    }

    private func mapCoreLogLevel(_ level: Int32) -> String {
        switch level {
        case ...1:
            return "fatal"
        case 2:
            return "error"
        case 3:
            return "warn"
        case 4:
            return "info"
        default:
            return "debug"
        }
    }

    private func makeAdapterError(code: Int, message: String) -> NSError {
        NSError(
            domain: "ai.allreal.oroproxy.packet-tunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
#endif
