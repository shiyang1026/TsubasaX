import Foundation
import TsubasaXDesktopCore
import TsubasaXShared

struct MacFakeTCPPrivilegeDecision: Equatable {
    let preferPrivileged: Bool
    let hasFakeTCPNodes: Bool
    let fakeTCPNodeNames: [String]
    let needsPrivilegedServiceSetup: Bool
}

enum MacFakeTCPRequirement {
    static func isFakeTCPTransport(_ transport: String) -> Bool {
        let normalized = transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "faketcp" || normalized == "faketcp-auto"
    }

    static func fakeTCPNodes(in nodes: [TsubasaNode]) -> [TsubasaNode] {
        nodes.filter { isFakeTCPTransport($0.transport) }
    }

    static func hasFakeTCPNodes(in nodes: [TsubasaNode]) -> Bool {
        nodes.contains { isFakeTCPTransport($0.transport) }
    }

    static func isDaemonInstalled(_ daemonState: HelperDaemonState) -> Bool {
        daemonState == .installed || daemonState == .needsUpdate
    }

    static func resolvePrivilege(
        nodes: [TsubasaNode],
        inboundMode: DesktopInboundMode,
        daemonState: HelperDaemonState
    ) -> MacFakeTCPPrivilegeDecision {
        let matched = fakeTCPNodes(in: nodes)
        let hasFakeTCP = !matched.isEmpty
        let daemonReady = isDaemonInstalled(daemonState)
        let preferPrivileged = inboundMode == .tun || (hasFakeTCP && daemonReady)
        let needsSetup = hasFakeTCP && inboundMode != .tun && !daemonReady
        return MacFakeTCPPrivilegeDecision(
            preferPrivileged: preferPrivileged,
            hasFakeTCPNodes: hasFakeTCP,
            fakeTCPNodeNames: matched.map(\.name),
            needsPrivilegedServiceSetup: needsSetup
        )
    }

    static func shouldShowPrivilegedServiceBanner(
        activeNodes: [TsubasaNode],
        helperMode: HelperRunMode,
        daemonState: HelperDaemonState,
        isActive: Bool
    ) -> Bool {
        guard hasFakeTCPNodes(in: activeNodes) else { return false }
        if isActive {
            return helperMode != .privilegedDaemon
        }
        return !isDaemonInstalled(daemonState)
    }

    static func editorNotice(
        language: AppLanguage,
        privilegedReady: Bool
    ) -> String {
        switch resolvedLanguage(language) {
        case .en:
            let base = "macOS FakeTCP requires no kernel driver, but needs the privileged background service (root). "
                + "It is currently experimental on macOS; AUTO (with AnyTLS fallback) is recommended for daily use."
            if privilegedReady { return base }
            return base + " Enable the privileged service from Overview or Settings → Network."
        case .ja:
            let base = "macOS の FakeTCP はドライバ不要ですが、特権バックグラウンドサービス（root 権限）が必要です。"
                + "現在 macOS では実験的機能のため、日常利用は AUTO（AnyTLS フォールバック）を推奨します。"
            if privilegedReady { return base }
            return base + "「概要」または「設定 → ネットワーク」から特権サービスを有効にしてください。"
        case .zhCN, .system:
            let base = "macOS 无驱动 FakeTCP 无需安装第三方驱动，但需要启用系统特权后台服务（root）。"
                + "该能力在 macOS 上仍处于实验阶段，日常推荐优先使用 AUTO（AnyTLS 回退）。"
            if privilegedReady { return base }
            return base + "当前未启用特权服务，请在「概览」或「设置 → 网络」中一键启用。"
        }
    }

    static func bannerTitle(language: AppLanguage) -> String {
        switch resolvedLanguage(language) {
        case .en:
            "FakeTCP Requires Privileged Service (Experimental)"
        case .ja:
            "FakeTCP には特権サービスが必要です（実験的）"
        case .zhCN, .system:
            "FakeTCP 节点需要系统特权服务（实验性）"
        }
    }

    static func bannerDetail(language: AppLanguage, nodeCount: Int, isActive: Bool) -> String {
        let countText = String(nodeCount)
        switch resolvedLanguage(language) {
        case .en:
            let stateText = isActive
                ? "Running in user mode; regular nodes continue working, "
                + "while \(countText) FakeTCP node(s) require root."
                : "Detected \(countText) active FakeTCP node(s); driverless BPF FakeTCP requires root."
            return stateText + " AUTO is recommended for daily use."
        case .ja:
            let stateText = isActive
                ? "ユーザーモードで動作中です。通常ノードは利用可能ですが、\(countText) 件の FakeTCP ノードには root 権限が必要です。"
                : "\(countText) 件の有効な FakeTCP ノードを検出しました。ドライバ不要 BPF FakeTCP には root 権限が必要です。"
            return stateText + "日常利用は AUTO を推奨します。"
        case .zhCN, .system:
            let stateText = isActive
                ? "当前以用户态运行，普通节点不受影响，但 \(countText) 个 FakeTCP 节点需 root 权限才可工作。"
                : "检测到 \(countText) 个已启用的 FakeTCP 节点，macOS 无驱动 BPF FakeTCP 需以 root 权限运行。"
            return stateText + "日常推荐优先使用 AUTO。"
        }
    }

    static func bannerActionTitle(language: AppLanguage) -> String {
        switch resolvedLanguage(language) {
        case .en: "Enable Privileged Service"
        case .ja: "特権サービスを有効化"
        case .zhCN, .system: "启用特权服务"
        }
    }

    private static func resolvedLanguage(_ language: AppLanguage) -> AppLanguage {
        guard language == .system else { return language }
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
        if preferred.hasPrefix("ja") { return .ja }
        if preferred.hasPrefix("en") { return .en }
        return .zhCN
    }
}
