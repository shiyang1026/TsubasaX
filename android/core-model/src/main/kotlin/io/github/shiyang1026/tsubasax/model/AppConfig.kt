package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
enum class ThemeMode {
    @SerialName("system")
    SYSTEM,

    @SerialName("light")
    LIGHT,

    @SerialName("dark")
    DARK,
}

@Serializable
data class SubscriptionProfile(
    @SerialName("id")
    val id: String,
    @SerialName("name")
    val name: String,
    @SerialName("url")
    val url: String,
    @SerialName("cadence")
    val cadence: String = "daily",
    @SerialName("enabled")
    val enabled: Boolean = true,
    @SerialName("etag")
    val etag: String? = null,
    @SerialName("last_updated_at")
    val lastUpdatedAt: String? = null,
    @SerialName("last_error")
    val lastError: String? = null,
    @SerialName("userinfo")
    val userinfo: SubscriptionUserinfo? = null,
    @SerialName("nodes")
    val nodes: List<AppNodeInput> = emptyList(),
)

@Serializable
data class StoredUserRule(
    @SerialName("id")
    val id: String,
    @SerialName("rule")
    val rule: AppUserRule,
    @SerialName("note")
    val note: String = "",
)

@Serializable
data class MeshConfig(
    @SerialName("enabled")
    val enabled: Boolean = false,
    @SerialName("enable_dht")
    val enableDht: Boolean = true,
    @SerialName("allow_remote_manage")
    val allowRemoteManage: Boolean = false,
    @SerialName("exits")
    val exits: List<AppMeshExitInput> = emptyList(),
)

@Serializable
data class AppConfig(
    @SerialName("schema_version")
    val schemaVersion: Int = TsubasaConstants.APP_CONFIG_SCHEMA_VERSION,
    @SerialName("outbound_mode")
    val outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
    @SerialName("manual_nodes")
    val manualNodes: List<AppNodeInput> = emptyList(),
    @SerialName("subscriptions")
    val subscriptions: List<SubscriptionProfile> = emptyList(),
    @SerialName("selected_members")
    val selectedMembers: Map<String, String> = emptyMap(),
    @SerialName("custom_groups")
    val customGroups: List<AppCustomGroup> = emptyList(),
    @SerialName("custom_rule_sets")
    val customRuleSets: List<AppCustomRuleSet> = emptyList(),
    @SerialName("user_rules")
    val userRules: List<StoredUserRule> = emptyList(),
    @SerialName("dns")
    val dns: AppDnsInput = AppDnsInput(),
    @SerialName("protocol_defaults")
    val protocolDefaults: AppProtocolOptions? = null,
    @SerialName("per_app_proxy")
    val perAppProxy: PerAppProxyConfig = PerAppProxyConfig(),
    @SerialName("tun_mtu")
    val tunMtu: Int = 0,
    @SerialName("conservative_mtu")
    val conservativeMtu: Boolean = false,
    @SerialName("url_test_url")
    val urlTestUrl: String = TsubasaConstants.DEFAULT_URL_TEST,
    @SerialName("ruleset_cadence")
    val rulesetCadence: String = "weekly",
    @SerialName("log_level")
    val logLevel: String = "info",
    @SerialName("theme_mode")
    val themeMode: ThemeMode = ThemeMode.SYSTEM,
    @SerialName("dynamic_color")
    val dynamicColor: Boolean = true,
    @SerialName("app_language")
    val appLanguage: String = TsubasaConstants.LANGUAGE_SYSTEM,
    @SerialName("onboarding_completed")
    val onboardingCompleted: Boolean = false,
    @SerialName("mesh")
    val mesh: MeshConfig = MeshConfig(),
) {
    fun hasActiveNodesOrMesh(): Boolean = allActiveNodes().isNotEmpty() || mesh.enabled

    fun isMeshOnlyMode(): Boolean = allActiveNodes().isEmpty() && mesh.enabled

    fun allActiveNodes(): List<AppNodeInput> {
        val seenNames = LinkedHashSet<String>()
        val result = ArrayList<AppNodeInput>(manualNodes.size)
        for (node in manualNodes) {
            val tag = node.name.trim()
            if (tag.isNotEmpty() && seenNames.add(tag)) {
                result.add(node)
            }
        }
        for (subscription in subscriptions) {
            if (!subscription.enabled) continue
            for (node in subscription.nodes) {
                val tag = node.name.trim()
                if (tag.isNotEmpty() && seenNames.add(tag)) {
                    result.add(node)
                }
            }
        }
        return result
    }

    fun toConfigBackup(
        exportedAt: String,
        appVersion: String? = null,
        redacted: Boolean = true,
    ): ConfigBackup =
        ConfigBackup(
            schemaVersion = TsubasaConstants.BACKUP_SCHEMA_VERSION,
            exportedAt = exportedAt,
            sourcePlatform = TsubasaConstants.PLATFORM_ANDROID,
            appVersion = appVersion?.ifBlank { null },
            redacted = redacted,
            manualNodes = manualNodes,
            subscriptions =
                subscriptions.map { sub ->
                    BackupSubscription(
                        name = sub.name,
                        url = sub.url,
                        cadence = sub.cadence,
                        enabled = sub.enabled,
                    )
                },
            userRules =
                userRules.map { item ->
                    BackupUserRule.fromAppUserRule(item.rule, item.note)
                },
            customGroups = customGroups,
            customRuleSets = customRuleSets,
            selectedMembers = selectedMembers,
            settings =
                BackupCoreSettings(
                    outboundMode = outboundMode,
                    rulesetCadence = rulesetCadence,
                    urlTestUrl = urlTestUrl,
                    logLevel = logLevel,
                    dns = dns,
                    protocolDefaults = protocolDefaults,
                    mesh =
                        mesh.takeIf {
                            it.enabled || !it.enableDht || it.allowRemoteManage || it.exits.isNotEmpty()
                        },
                ),
        )
}
