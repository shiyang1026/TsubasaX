@file:OptIn(ExperimentalSerializationApi::class)

package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class BackupSubscription(
    @SerialName("name")
    val name: String,
    @SerialName("url")
    val url: String,
    @SerialName("cadence")
    val cadence: String? = null,
    @SerialName("enabled")
    val enabled: Boolean? = null,
)

// Flattens Go BackupUserRule's embedded AppUserRule fields to match core/profile/backup.go JSON layout.
@Serializable
data class BackupUserRule(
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
    @SerialName("note")
    val note: String? = null,
) {
    fun toAppUserRule(): AppUserRule =
        AppUserRule(
            kind = kind,
            pattern = pattern,
            domain = domain,
            domainSuffix = domainSuffix,
            domainKeyword = domainKeyword,
            domainRegex = domainRegex,
            ipCidr = ipCidr,
            processName = processName,
            outbound = outbound,
            reject = reject,
            enabled = enabled,
        )

    companion object {
        fun fromAppUserRule(
            rule: AppUserRule,
            note: String? = null,
        ): BackupUserRule =
            BackupUserRule(
                kind = rule.kind,
                pattern = rule.pattern,
                domain = rule.domain,
                domainSuffix = rule.domainSuffix,
                domainKeyword = rule.domainKeyword,
                domainRegex = rule.domainRegex,
                ipCidr = rule.ipCidr,
                processName = rule.processName,
                outbound = rule.outbound,
                reject = rule.reject,
                enabled = rule.enabled,
                note = note?.ifBlank { null },
            )
    }
}

@Serializable
data class BackupCoreSettings(
    @SerialName("outbound_mode")
    val outboundMode: String? = null,
    @SerialName("ruleset_cadence")
    val rulesetCadence: String? = null,
    @SerialName("url_test_url")
    val urlTestUrl: String? = null,
    @SerialName("log_level")
    val logLevel: String? = null,
    @SerialName("mixed_port")
    val mixedPort: Int = 0,
    @SerialName("allow_lan")
    val allowLan: Boolean = false,
    @SerialName("dns")
    val dns: AppDnsInput = AppDnsInput(),
    @SerialName("protocol_defaults")
    val protocolDefaults: AppProtocolOptions? = null,
    @SerialName("mesh")
    val mesh: MeshConfig? = null,
)

@Serializable
data class ConfigBackup(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("schema_version")
    val schemaVersion: Int = TsubasaConstants.BACKUP_SCHEMA_VERSION,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("exported_at")
    val exportedAt: String = "",
    @SerialName("source_platform")
    val sourcePlatform: String? = TsubasaConstants.PLATFORM_ANDROID,
    @SerialName("app_version")
    val appVersion: String? = null,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("redacted")
    val redacted: Boolean = true,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("manual_nodes")
    val manualNodes: List<AppNodeInput> = emptyList(),
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("subscriptions")
    val subscriptions: List<BackupSubscription> = emptyList(),
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("user_rules")
    val userRules: List<BackupUserRule> = emptyList(),
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("custom_groups")
    val customGroups: List<AppCustomGroup> = emptyList(),
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("custom_rule_sets")
    val customRuleSets: List<AppCustomRuleSet> = emptyList(),
    @SerialName("selected_members")
    val selectedMembers: Map<String, String> = emptyMap(),
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("settings")
    val settings: BackupCoreSettings = BackupCoreSettings(),
)

@Serializable
data class ExportBackupRequest(
    @SerialName("mode")
    val mode: String? = TsubasaConstants.BACKUP_EXPORT_MODE_REDACTED,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("backup")
    val backup: ConfigBackup,
)

@Serializable
data class BackupSummary(
    @SerialName("manual_node_count")
    val manualNodeCount: Int = 0,
    @SerialName("nodes_missing_credentials")
    val nodesMissingCredentials: Int = 0,
    @SerialName("subscription_count")
    val subscriptionCount: Int = 0,
    @SerialName("subscriptions_redacted")
    val subscriptionsRedacted: Int = 0,
    @SerialName("user_rule_count")
    val userRuleCount: Int = 0,
    @SerialName("custom_group_count")
    val customGroupCount: Int = 0,
    @SerialName("custom_rule_set_count")
    val customRuleSetCount: Int = 0,
)

@Serializable
data class BackupValidationResult(
    @SerialName("valid")
    val valid: Boolean = false,
    @SerialName("schema_version")
    val schemaVersion: Int = 0,
    @SerialName("original_schema_version")
    val originalSchemaVersion: Int = 0,
    @SerialName("migrated")
    val migrated: Boolean = false,
    @SerialName("redacted")
    val redacted: Boolean = false,
    @SerialName("summary")
    val summary: BackupSummary = BackupSummary(),
    @SerialName("warnings")
    val warnings: List<String> = emptyList(),
    @SerialName("backup")
    val backup: ConfigBackup = ConfigBackup(),
)
