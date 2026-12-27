package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.encodeToString

data class ProfileBuildContext(
    val selfPackageName: String,
    val cacheFilePath: String? = null,
    val rulesetDir: String? = null,
    val meshStateDir: String? = null,
    val controlApi: AppControlApiInput? = null,
    val logDisabled: Boolean = false,
    val routeExcludeAddress: List<String> = emptyList(),
    val oomMemoryLimitMb: Int = 0,
    val oomSafetyMarginMb: Int = 0,
)

object AppProfileRequestBuilder {
    fun buildProfileRequest(
        config: AppConfig,
        context: ProfileBuildContext,
    ): AppProfileRequest {
        val resolvedPerApp = config.perAppProxy.normalizeForVpn(context.selfPackageName)
        val effectiveMtu =
            when {
                config.tunMtu <= 0 -> 0
                config.tunMtu < TsubasaConstants.MIN_TUN_MTU -> TsubasaConstants.MIN_TUN_MTU
                else -> config.tunMtu
            }
        // Android strictly runs in Consumer mode to stay within mobile memory budgets.
        val meshInput =
            if (config.mesh.enabled) {
                AppMeshInput(
                    enabled = true,
                    stateDir = context.meshStateDir?.trim()?.ifEmpty { null },
                    transport = TsubasaConstants.MESH_TRANSPORT_UDP,
                    enableDht = config.mesh.enableDht,
                    exposeLocalPorts = false,
                    allowMeshOnly = true,
                    allowRemoteManage = config.mesh.allowRemoteManage,
                    exits = config.mesh.exits,
                )
            } else {
                null
            }

        return AppProfileRequest(
            platform = TsubasaConstants.PLATFORM_ANDROID,
            inboundMode = TsubasaConstants.INBOUND_TUN,
            outboundMode = config.outboundMode.trim().ifEmpty { TsubasaConstants.OUTBOUND_MODE_RULE },
            nodes = config.allActiveNodes(),
            mesh = meshInput,
            selectedMembers = config.selectedMembers,
            customGroups = config.customGroups,
            customRuleSets = config.customRuleSets,
            userRules = config.userRules.map { it.rule },
            dns = config.dns,
            protocolDefaults = config.protocolDefaults,
            tun =
                AppTunInput(
                    mtu = effectiveMtu,
                    conservativeMtu = config.conservativeMtu,
                    routeExcludeAddress = context.routeExcludeAddress,
                    includePackage = resolvedPerApp.includePackages,
                    excludePackage = resolvedPerApp.excludePackages,
                ),
            urlTestUrl = config.urlTestUrl.trim().ifEmpty { null },
            logLevel = config.logLevel.trim().ifEmpty { null },
            logDisabled = context.logDisabled,
            cacheFilePath = context.cacheFilePath?.trim()?.ifEmpty { null },
            rulesetDir = context.rulesetDir?.trim()?.ifEmpty { null },
            controlApi = context.controlApi,
            oomMemoryLimitMb = context.oomMemoryLimitMb,
            oomSafetyMarginMb = context.oomSafetyMarginMb,
        )
    }

    fun buildProfileRequestJson(
        config: AppConfig,
        context: ProfileBuildContext,
    ): String = TsubasaJson.codec.encodeToString(buildProfileRequest(config, context))

    fun buildDelayProbeRequest(
        config: AppConfig,
        controlAddr: String,
        targetNodes: List<String> = emptyList(),
        bearerToken: String? = null,
    ): DelayProbeProfileRequest =
        DelayProbeProfileRequest(
            platform = TsubasaConstants.PLATFORM_ANDROID,
            nodes = config.allActiveNodes(),
            targetNodes = targetNodes,
            protocolDefaults = config.protocolDefaults,
            controlAddr = controlAddr.trim(),
            bearerToken = bearerToken?.ifEmpty { null },
            enableIpv6 = config.dns.enableIpv6,
            urlTestUrl = config.urlTestUrl.trim().ifEmpty { null },
        )

    fun buildDelayProbeRequestJson(
        config: AppConfig,
        controlAddr: String,
        targetNodes: List<String> = emptyList(),
        bearerToken: String? = null,
    ): String =
        TsubasaJson.codec.encodeToString(
            buildDelayProbeRequest(
                config = config,
                controlAddr = controlAddr,
                targetNodes = targetNodes,
                bearerToken = bearerToken,
            ),
        )
}
