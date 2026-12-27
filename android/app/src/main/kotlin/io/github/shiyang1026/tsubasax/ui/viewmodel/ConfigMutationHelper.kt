package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppCustomGroup
import io.github.shiyang1026.tsubasax.model.AppCustomRuleSet
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.AppUserRule
import io.github.shiyang1026.tsubasax.model.ConfigBackup
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.model.StoredUserRule
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import java.util.UUID

object ConfigMutationHelper {
    fun upsertManualNode(
        config: AppConfig,
        node: AppNodeInput,
        originalName: String? = null,
    ): AppConfig {
        val targetName = originalName?.trim().takeUnless { it.isNullOrEmpty() } ?: node.name.trim()
        val updatedList = config.manualNodes.toMutableList()
        val index = updatedList.indexOfFirst { it.name.trim() == targetName }
        if (index >= 0) {
            updatedList[index] = node
        } else {
            updatedList.add(node)
        }
        return config.copy(manualNodes = updatedList)
    }

    fun deleteManualNode(
        config: AppConfig,
        nodeName: String,
    ): AppConfig = config.copy(manualNodes = config.manualNodes.filterNot { it.name == nodeName })

    fun addManualNodesDeduplicated(
        config: AppConfig,
        newNodes: List<AppNodeInput>,
    ): Pair<AppConfig, Int> {
        val existingNames = config.manualNodes.map { it.name.trim() }.toMutableSet()
        val merged = config.manualNodes.toMutableList()
        var added = 0
        for (node in newNodes) {
            val baseName = node.name.trim().ifEmpty { node.server.trim() }
            if (baseName.isEmpty()) continue
            var candidate = baseName
            var suffix = 2
            while (!existingNames.add(candidate)) {
                candidate = "$baseName-$suffix"
                suffix++
            }
            merged.add(node.copy(name = candidate))
            added++
        }
        return config.copy(manualNodes = merged) to added
    }

    fun upsertSubscription(
        config: AppConfig,
        subscription: SubscriptionProfile,
    ): AppConfig {
        val list = config.subscriptions.toMutableList()
        val index = list.indexOfFirst { it.id == subscription.id }
        if (index >= 0) {
            list[index] = subscription
        } else {
            list.add(subscription)
        }
        return config.copy(subscriptions = list)
    }

    fun deleteSubscription(
        config: AppConfig,
        subscriptionId: String,
    ): AppConfig = config.copy(subscriptions = config.subscriptions.filterNot { it.id == subscriptionId })

    fun upsertCustomGroup(
        config: AppConfig,
        group: AppCustomGroup,
        originalTag: String? = null,
    ): AppConfig {
        val key = originalTag?.trim().takeUnless { it.isNullOrEmpty() } ?: group.tag.trim()
        val list = config.customGroups.toMutableList()
        val index = list.indexOfFirst { it.tag.trim() == key }
        if (index >= 0) {
            list[index] = group
        } else {
            list.add(group)
        }
        return config.copy(customGroups = list)
    }

    fun deleteCustomGroup(
        config: AppConfig,
        tag: String,
    ): AppConfig =
        config.copy(
            customGroups = config.customGroups.filterNot { it.tag == tag },
            selectedMembers = config.selectedMembers - tag,
        )

    fun upsertUserRule(
        config: AppConfig,
        storedRule: StoredUserRule,
    ): AppConfig {
        val list = config.userRules.toMutableList()
        val index = list.indexOfFirst { it.id == storedRule.id }
        if (index >= 0) {
            list[index] = storedRule
        } else {
            list.add(0, storedRule)
        }
        return config.copy(userRules = list)
    }

    fun deleteUserRule(
        config: AppConfig,
        ruleId: String,
    ): AppConfig = config.copy(userRules = config.userRules.filterNot { it.id == ruleId })

    fun moveUserRule(
        config: AppConfig,
        ruleId: String,
        delta: Int,
    ): AppConfig {
        val list = config.userRules.toMutableList()
        val index = list.indexOfFirst { it.id == ruleId }
        val target = index + delta
        if (index < 0 || target !in list.indices) return config
        val item = list.removeAt(index)
        list.add(target, item)
        return config.copy(userRules = list)
    }

    fun toggleUserRuleEnabled(
        config: AppConfig,
        ruleId: String,
        enabled: Boolean,
    ): AppConfig =
        config.copy(
            userRules =
                config.userRules.map { item ->
                    if (item.id == ruleId) {
                        item.copy(rule = item.rule.copy(enabled = enabled))
                    } else {
                        item
                    }
                },
        )

    fun upsertCustomRuleSet(
        config: AppConfig,
        ruleSet: AppCustomRuleSet,
        originalTag: String? = null,
    ): AppConfig {
        val key = originalTag?.trim().takeUnless { it.isNullOrEmpty() } ?: ruleSet.tag.trim()
        val list = config.customRuleSets.toMutableList()
        val index = list.indexOfFirst { it.tag.trim() == key }
        if (index >= 0) {
            list[index] = ruleSet
        } else {
            list.add(ruleSet)
        }
        return config.copy(customRuleSets = list)
    }

    fun deleteCustomRuleSet(
        config: AppConfig,
        tag: String,
    ): AppConfig = config.copy(customRuleSets = config.customRuleSets.filterNot { it.tag == tag })

    fun togglePerAppPackage(
        config: AppConfig,
        packageName: String,
        selfPackageName: String,
    ): AppConfig {
        if (packageName == selfPackageName) return config
        val next = config.perAppProxy.packages.toMutableSet()
        if (!next.add(packageName)) {
            next.remove(packageName)
        }
        return config.copy(perAppProxy = config.perAppProxy.copy(packages = next))
    }

    fun setPerAppMode(
        config: AppConfig,
        mode: PerAppProxyMode,
    ): AppConfig = config.copy(perAppProxy = config.perAppProxy.copy(mode = mode))

    fun applyValidatedBackup(
        current: AppConfig,
        backup: ConfigBackup,
    ): AppConfig =
        current.copy(
            outboundMode = backup.settings.outboundMode?.ifBlank { null } ?: TsubasaConstants.OUTBOUND_MODE_RULE,
            manualNodes = backup.manualNodes,
            subscriptions =
                backup.subscriptions.map { sub ->
                    SubscriptionProfile(
                        id = UUID.randomUUID().toString(),
                        name = sub.name,
                        url = sub.url,
                        cadence = sub.cadence?.ifBlank { null } ?: "daily",
                        enabled = sub.enabled != false,
                    )
                },
            selectedMembers = backup.selectedMembers,
            customGroups = backup.customGroups,
            customRuleSets = backup.customRuleSets,
            userRules =
                backup.userRules.map { rule ->
                    StoredUserRule(
                        id = UUID.randomUUID().toString(),
                        rule = rule.toAppUserRule(),
                        note = rule.note.orEmpty(),
                    )
                },
            dns = backup.settings.dns,
            protocolDefaults = backup.settings.protocolDefaults,
            urlTestUrl = backup.settings.urlTestUrl?.ifBlank { null } ?: TsubasaConstants.DEFAULT_URL_TEST,
            rulesetCadence = backup.settings.rulesetCadence?.ifBlank { null } ?: "weekly",
            logLevel = backup.settings.logLevel?.ifBlank { null } ?: "info",
            mesh = backup.settings.mesh ?: current.mesh,
        )

    fun createDomainRule(
        domain: String,
        outbound: String,
        reject: Boolean,
        note: String = "",
    ): StoredUserRule {
        val cleanDomain = domain.trim().removePrefix(".")
        val rule =
            AppUserRule(
                kind = "DOMAIN-SUFFIX",
                pattern = cleanDomain,
                outbound = if (reject) null else outbound,
                reject = reject,
                enabled = true,
            )
        return StoredUserRule(
            id = UUID.randomUUID().toString(),
            rule = rule,
            note = note.ifBlank { "快捷规则: $cleanDomain" },
        )
    }
}
