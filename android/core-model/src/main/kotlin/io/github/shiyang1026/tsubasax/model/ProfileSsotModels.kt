@file:OptIn(ExperimentalSerializationApi::class)

package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class AppProtocolOptions(
    @SerialName("paths")
    val paths: Int? = null,
    @SerialName("hop")
    val hop: String? = null,
    @SerialName("fec")
    val fec: Boolean? = null,
    @SerialName("fec_min_redundancy")
    val fecMinRedundancy: Int? = null,
    @SerialName("fec_residual_target")
    val fecResidualTarget: Double? = null,
    @SerialName("harq")
    val harq: Boolean? = null,
    @SerialName("no_tail_repair")
    val noTailRepair: Boolean? = null,
    @SerialName("autotune")
    val autotune: String? = null,
    @SerialName("udp_over_stream")
    val udpOverStream: Boolean? = null,
    @SerialName("max_rate")
    val maxRate: String? = null,
    @SerialName("conn_window")
    val connWindow: Long? = null,
    @SerialName("mtu")
    val mtu: Int? = null,
    @SerialName("http3_downgrade")
    val http3Downgrade: Boolean? = null,
    @SerialName("rests")
    val rests: Boolean? = null,
    @SerialName("fallback_timeout")
    val fallbackTimeout: String? = null,
)

@Serializable
data class AppNodeInput(
    @SerialName("name")
    val name: String,
    @SerialName("server")
    val server: String,
    @SerialName("tcp_server")
    val tcpServer: String? = null,
    @SerialName("password")
    val password: String? = null,
    @SerialName("psk")
    val psk: String? = null,
    @SerialName("via_password")
    val viaPassword: String? = null,
    @SerialName("via_psk")
    val viaPsk: String? = null,
    @SerialName("transport")
    val transport: String? = null,
    @SerialName("obfs")
    val obfs: Boolean = false,
    @SerialName("obfs_prefix")
    val obfsPrefix: String? = null,
    @SerialName("sni")
    val sni: String? = null,
    @SerialName("pin")
    val pin: String? = null,
    @SerialName("look")
    val look: String? = null,
    @SerialName("hello")
    val hello: String? = null,
    @SerialName("ip")
    val ip: String? = null,
    @SerialName("also")
    val also: List<String> = emptyList(),
    @SerialName("protocol")
    val protocol: AppProtocolOptions? = null,
    @SerialName("enabled")
    val enabled: Boolean? = null,
) {
    fun isEffectivelyEnabled(): Boolean = enabled != false
}

@Serializable
data class AppCustomRuleSet(
    @SerialName("tag")
    val tag: String,
    @SerialName("url")
    val url: String,
    @SerialName("format")
    val format: String? = null,
    @SerialName("outbound")
    val outbound: String? = null,
    @SerialName("reject")
    val reject: Boolean = false,
    @SerialName("enabled")
    val enabled: Boolean? = null,
) {
    fun isEffectivelyEnabled(): Boolean = enabled != false
}

@Serializable
data class AppCustomGroup(
    @SerialName("tag")
    val tag: String,
    @SerialName("type")
    val type: String,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("outbounds")
    val outbounds: List<String> = emptyList(),
    @SerialName("default")
    val default: String? = null,
    @SerialName("url")
    val url: String? = null,
    @SerialName("interval")
    val interval: String? = null,
    @SerialName("tolerance")
    val tolerance: Int = 0,
    @SerialName("idle_timeout")
    val idleTimeout: String? = null,
    @SerialName("strategy")
    val strategy: String? = null,
    @SerialName("interrupt_exist_connections")
    val interruptExistConnections: Boolean = false,
)

@Serializable
data class AppUserRule(
    @SerialName("kind")
    val kind: String? = null,
    @SerialName("pattern")
    val pattern: String? = null,
    @SerialName("domain")
    val domain: List<String> = emptyList(),
    @SerialName("domain_suffix")
    val domainSuffix: List<String> = emptyList(),
    @SerialName("domain_keyword")
    val domainKeyword: List<String> = emptyList(),
    @SerialName("domain_regex")
    val domainRegex: List<String> = emptyList(),
    @SerialName("ip_cidr")
    val ipCidr: List<String> = emptyList(),
    @SerialName("process_name")
    val processName: List<String> = emptyList(),
    @SerialName("outbound")
    val outbound: String? = null,
    @SerialName("reject")
    val reject: Boolean = false,
    @SerialName("enabled")
    val enabled: Boolean? = null,
) {
    fun isEffectivelyEnabled(): Boolean = enabled != false
}

@Serializable
data class AppDnsInput(
    @SerialName("disable_fakeip")
    val disableFakeIp: Boolean = false,
    @SerialName("fakeip_v4_range")
    val fakeIpv4Range: String? = null,
    @SerialName("fakeip_v6_range")
    val fakeIpv6Range: String? = null,
    @SerialName("remote_protocol")
    val remoteProtocol: String? = null,
    @SerialName("remote_server")
    val remoteServer: String? = null,
    @SerialName("remote_port")
    val remotePort: Int = 0,
    @SerialName("remote_path")
    val remotePath: String? = null,
    @SerialName("direct_protocol")
    val directProtocol: String? = null,
    @SerialName("direct_server")
    val directServer: String? = null,
    @SerialName("direct_port")
    val directPort: Int = 0,
    @SerialName("direct_path")
    val directPath: String? = null,
    @SerialName("bootstrap_server")
    val bootstrapServer: String? = null,
    @SerialName("enable_ipv6")
    val enableIpv6: Boolean = false,
)

@Serializable
data class AppTunInput(
    @SerialName("interface_name")
    val interfaceName: String? = null,
    @SerialName("mtu")
    val mtu: Int = 0,
    @SerialName("stack")
    val stack: String? = null,
    @SerialName("auto_route")
    val autoRoute: Boolean? = null,
    @SerialName("strict_route")
    val strictRoute: Boolean? = null,
    @SerialName("ipv4_address")
    val ipv4Address: String? = null,
    @SerialName("ipv6_address")
    val ipv6Address: String? = null,
    @SerialName("include_all_networks")
    val includeAllNetworks: Boolean = false,
    @SerialName("conservative_mtu")
    val conservativeMtu: Boolean = false,
    @SerialName("exclude_local_and_continuity")
    val excludeLocalAndContinuity: Boolean = false,
    @SerialName("route_exclude_address")
    val routeExcludeAddress: List<String> = emptyList(),
    @SerialName("include_package")
    val includePackage: List<String> = emptyList(),
    @SerialName("exclude_package")
    val excludePackage: List<String> = emptyList(),
)

@Serializable
data class AppControlApiInput(
    @SerialName("listen")
    val listen: String? = null,
    @SerialName("secret")
    val secret: String? = null,
    @SerialName("external_ui")
    val externalUi: String? = null,
    @SerialName("allowed_origins")
    val allowedOrigins: List<String> = emptyList(),
)

@Serializable
data class AppMeshExitInput(
    @SerialName("tag")
    val tag: String,
    @SerialName("exit_node")
    val exitNode: String,
    @SerialName("via_node")
    val viaNode: String? = null,
    @SerialName("enabled")
    val enabled: Boolean? = null,
) {
    fun isEffectivelyEnabled(): Boolean = enabled != false
}

@Serializable
data class AppMeshInput(
    @SerialName("enabled")
    val enabled: Boolean = false,
    @SerialName("state_dir")
    val stateDir: String? = null,
    @SerialName("transport")
    val transport: String? = null,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("enable_dht")
    val enableDht: Boolean? = true,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("expose_local_ports")
    val exposeLocalPorts: Boolean = false,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("allow_mesh_only")
    val allowMeshOnly: Boolean = true,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("allow_remote_manage")
    val allowRemoteManage: Boolean = false,
    @SerialName("adapter_addr")
    val adapterAddr: String? = null,
    @SerialName("adapter_mtu")
    val adapterMtu: Int = 0,
    @SerialName("exits")
    val exits: List<AppMeshExitInput> = emptyList(),
)

@Serializable
data class AppProfileRequest(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("platform")
    val platform: String = TsubasaConstants.PLATFORM_ANDROID,
    @SerialName("inbound_mode")
    val inboundMode: String? = null,
    @SerialName("outbound_mode")
    val outboundMode: String? = null,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("nodes")
    val nodes: List<AppNodeInput> = emptyList(),
    @SerialName("mesh")
    val mesh: AppMeshInput? = null,
    @SerialName("selected_members")
    val selectedMembers: Map<String, String> = emptyMap(),
    @SerialName("custom_groups")
    val customGroups: List<AppCustomGroup> = emptyList(),
    @SerialName("custom_rule_sets")
    val customRuleSets: List<AppCustomRuleSet> = emptyList(),
    @SerialName("user_rules")
    val userRules: List<AppUserRule> = emptyList(),
    @SerialName("dns")
    val dns: AppDnsInput = AppDnsInput(),
    @SerialName("protocol_defaults")
    val protocolDefaults: AppProtocolOptions? = null,
    @SerialName("mixed_port")
    val mixedPort: Int = 0,
    @SerialName("allow_lan")
    val allowLan: Boolean = false,
    @SerialName("tun")
    val tun: AppTunInput = AppTunInput(),
    @SerialName("url_test_url")
    val urlTestUrl: String? = null,
    @SerialName("log_level")
    val logLevel: String? = null,
    @SerialName("log_disabled")
    val logDisabled: Boolean = false,
    @SerialName("cache_file_path")
    val cacheFilePath: String? = null,
    @SerialName("ruleset_dir")
    val rulesetDir: String? = null,
    @SerialName("control_api")
    val controlApi: AppControlApiInput? = null,
    @SerialName("oom_memory_limit_mb")
    val oomMemoryLimitMb: Int = 0,
    @SerialName("oom_safety_margin_mb")
    val oomSafetyMarginMb: Int = 0,
)

@Serializable
data class AppProfileResponse(
    @SerialName("config_json")
    val configJson: String = "",
    @SerialName("server_hosts")
    val serverHosts: List<String> = emptyList(),
)

@Serializable
data class DelayProbeProfileRequest(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("platform")
    val platform: String = TsubasaConstants.PLATFORM_ANDROID,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("nodes")
    val nodes: List<AppNodeInput> = emptyList(),
    @SerialName("target_nodes")
    val targetNodes: List<String> = emptyList(),
    @SerialName("protocol_defaults")
    val protocolDefaults: AppProtocolOptions? = null,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("control_addr")
    val controlAddr: String = "",
    @SerialName("bearer_token")
    val bearerToken: String? = null,
    @SerialName("enable_ipv6")
    val enableIpv6: Boolean = false,
    @SerialName("url_test_url")
    val urlTestUrl: String? = null,
)

@Serializable
data class TsubasaParsedNode(
    @SerialName("name")
    val name: String = "",
    @SerialName("server")
    val server: String = "",
    @SerialName("password")
    val password: String = "",
    @SerialName("transport")
    val transport: String = "udp",
    @SerialName("obfs")
    val obfs: Boolean = false,
    @SerialName("obfs_prefix")
    val obfsPrefix: String = "",
    @SerialName("sni")
    val sni: String? = null,
    @SerialName("pin")
    val pin: String? = null,
    @SerialName("look")
    val look: String? = null,
    @SerialName("hello")
    val hello: String? = null,
    @SerialName("ip")
    val ip: String? = null,
    @SerialName("also")
    val also: String? = null,
    @SerialName("via")
    val via: String? = null,
) {
    fun toAppNodeInput(
        psk: String? = null,
        viaPsk: String? = null,
    ): AppNodeInput =
        AppNodeInput(
            name = name,
            server = server,
            password = password.ifBlank { null },
            psk = psk?.ifBlank { null },
            viaPassword = via?.ifBlank { null },
            viaPsk = viaPsk?.ifBlank { null },
            transport = transport.ifBlank { null },
            obfs = obfs,
            obfsPrefix = obfsPrefix.ifBlank { null },
            sni = sni?.trim()?.ifEmpty { null },
            pin = pin?.trim()?.ifEmpty { null },
            look = look?.trim()?.ifEmpty { null },
            hello = hello?.trim()?.ifEmpty { null },
            ip = ip?.trim()?.ifEmpty { null },
            also =
                also
                    ?.split(',')
                    ?.map { it.trim() }
                    ?.filter { it.isNotEmpty() }
                    .orEmpty(),
        )
}

@Serializable
data class TsubasaSubscriptionNodesResponse(
    @SerialName("nodes")
    val nodes: List<TsubasaParsedNode> = emptyList(),
)

@Serializable
data class TsubasaFormatUriResponse(
    @SerialName("uri")
    val uri: String = "",
)
