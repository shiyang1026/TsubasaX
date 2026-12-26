@file:OptIn(ExperimentalSerializationApi::class)

package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class RulesetRecord(
    @SerialName("tag")
    val tag: String = "",
    @SerialName("path")
    val path: String = "",
    @SerialName("url")
    val url: String = "",
    @SerialName("format")
    val format: String? = null,
    @SerialName("custom")
    val custom: Boolean = false,
    @SerialName("origin")
    val origin: String = "",
    @SerialName("sha256")
    val sha256: String = "",
    @SerialName("etag")
    val etag: String? = null,
    @SerialName("size")
    val size: Long = 0L,
    @SerialName("updated_at")
    val updatedAt: String = "",
    @SerialName("last_attempt_at")
    val lastAttemptAt: String? = null,
    @SerialName("last_error")
    val lastError: String? = null,
)

@Serializable
data class CustomSourceInput(
    @SerialName("tag")
    val tag: String,
    @SerialName("url")
    val url: String,
    @SerialName("format")
    val format: String? = null,
    @SerialName("sha256")
    val sha256: String? = null,
    @SerialName("sha256_url")
    val sha256Url: String? = null,
)

@Serializable
data class RulesetSyncRequest(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("dir")
    val dir: String,
    @SerialName("include_builtin")
    val includeBuiltin: Boolean? = null,
    @SerialName("custom_sources")
    val customSources: List<CustomSourceInput> = emptyList(),
    @SerialName("tags")
    val tags: List<String> = emptyList(),
)

@Serializable
data class RulesetSyncResponse(
    @SerialName("rulesets")
    val rulesets: List<RulesetRecord> = emptyList(),
    @SerialName("errors")
    val errors: Map<String, String> = emptyMap(),
)

@Serializable
data class RulesetStatusRequest(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("dir")
    val dir: String,
    @SerialName("include_builtin")
    val includeBuiltin: Boolean? = null,
    @SerialName("custom_sources")
    val customSources: List<CustomSourceInput> = emptyList(),
)

@Serializable
data class RulesetStatusResponse(
    @SerialName("rulesets")
    val rulesets: List<RulesetRecord> = emptyList(),
)

@Serializable
data class RulesetDeleteRequest(
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("dir")
    val dir: String,
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    @SerialName("tag")
    val tag: String,
)

@Serializable
data class RulesetDeleteResponse(
    @SerialName("tag")
    val tag: String = "",
    @SerialName("deleted")
    val deleted: Boolean = false,
)
