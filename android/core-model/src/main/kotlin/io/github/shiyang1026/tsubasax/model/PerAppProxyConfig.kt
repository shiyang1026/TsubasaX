package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
enum class PerAppProxyMode {
    @SerialName("off")
    OFF,

    @SerialName("bypass")
    BYPASS,

    @SerialName("proxy")
    PROXY,
}

data class ResolvedPerAppProxy(
    val effectiveMode: PerAppProxyMode,
    val includePackages: List<String>,
    val excludePackages: List<String>,
)

@Serializable
data class PerAppProxyConfig(
    @SerialName("mode")
    val mode: PerAppProxyMode = PerAppProxyMode.OFF,
    @SerialName("packages")
    val packages: Set<String> = emptySet(),
) {
    // Guarantees mutual exclusion between allow/disallow lists and excludes selfPackageName to prevent TUN loops.
    fun normalizeForVpn(selfPackageName: String): ResolvedPerAppProxy {
        val selfPkg = selfPackageName.trim()
        val cleaned =
            packages
                .asSequence()
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .toSortedSet()

        return when (mode) {
            PerAppProxyMode.OFF -> {
                val excluded = if (selfPkg.isNotEmpty()) listOf(selfPkg) else emptyList()
                ResolvedPerAppProxy(
                    effectiveMode = PerAppProxyMode.OFF,
                    includePackages = emptyList(),
                    excludePackages = excluded,
                )
            }

            PerAppProxyMode.BYPASS -> {
                if (selfPkg.isNotEmpty()) {
                    cleaned.add(selfPkg)
                }
                ResolvedPerAppProxy(
                    effectiveMode = PerAppProxyMode.BYPASS,
                    includePackages = emptyList(),
                    excludePackages = cleaned.toList(),
                )
            }

            PerAppProxyMode.PROXY -> {
                if (selfPkg.isNotEmpty()) {
                    cleaned.remove(selfPkg)
                }
                if (cleaned.isEmpty()) {
                    val excluded = if (selfPkg.isNotEmpty()) listOf(selfPkg) else emptyList()
                    ResolvedPerAppProxy(
                        effectiveMode = PerAppProxyMode.OFF,
                        includePackages = emptyList(),
                        excludePackages = excluded,
                    )
                } else {
                    ResolvedPerAppProxy(
                        effectiveMode = PerAppProxyMode.PROXY,
                        includePackages = cleaned.toList(),
                        excludePackages = emptyList(),
                    )
                }
            }
        }
    }
}
