package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class SelectorSwitchRequest(
    @SerialName("group")
    val group: String,
    @SerialName("target")
    val target: String,
    @SerialName("prewarm")
    val prewarm: Boolean = true,
    @SerialName("force")
    val force: Boolean = false,
    @SerialName("timeout_ms")
    val timeoutMs: Int = TsubasaConstants.DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS,
)

@Serializable
data class SelectorSwitchResult(
    @SerialName("group")
    val group: String = "",
    @SerialName("previous")
    val previous: String = "",
    @SerialName("target")
    val target: String = "",
    @SerialName("switched")
    val switched: Boolean = false,
    @SerialName("prewarmed")
    val prewarmed: Boolean = false,
    @SerialName("forced")
    val forced: Boolean = false,
    @SerialName("duration_ms")
    val durationMs: Long = 0L,
    @SerialName("reason")
    val reason: String = "",
)
