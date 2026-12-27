package io.github.shiyang1026.tsubasax.model

object TsubasaConstants {
    const val PLATFORM_ANDROID = "android"
    const val PLATFORM_IOS = "ios"
    const val PLATFORM_MACOS = "macos"
    const val PLATFORM_WINDOWS = "windows"

    const val INBOUND_TUN = "tun"
    const val INBOUND_SYSTEM_PROXY = "system_proxy"
    const val INBOUND_BOTH = "both"

    const val OUTBOUND_MODE_RULE = "rule"
    const val OUTBOUND_MODE_GLOBAL = "global"
    const val OUTBOUND_MODE_DIRECT = "direct"

    const val GROUP_DEFAULT = "默认出口"
    const val GROUP_AI = "AI 专线"
    const val GROUP_DIRECT_CN = "国内直连"
    const val GROUP_AUTO = "自动选择"
    const val GROUP_FALLBACK = "故障转移"

    const val OUTBOUND_DIRECT = "direct"
    const val OUTBOUND_BLOCK = "block"

    const val MESH_ENDPOINT_TAG = "mesh"
    const val MESH_TRANSPORT_UDP = "udp"
    const val MESH_CONTROL_PREFIX = "/tsubasax/mesh"
    const val MESH_ONLY_NODE_LABEL = "仅组网"
    const val MESH_PRIMARY_NETWORK_ID = "primary"

    const val SELECTOR_SWITCH_ROUTE = "/tsubasax/selector/switch"
    const val DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS = 5000

    val RESERVED_OUTBOUND_TAGS: Set<String> =
        setOf(
            OUTBOUND_DIRECT,
            OUTBOUND_BLOCK,
            GROUP_DEFAULT,
            GROUP_AI,
            GROUP_DIRECT_CN,
            GROUP_AUTO,
            GROUP_FALLBACK,
        )

    const val RULESET_GEOSITE_CN = "geosite-cn"
    const val RULESET_GEOIP_CN = "geoip-cn"
    const val RULESET_GEOSITE_AI = "geosite-ai"

    val BUILTIN_RULESET_TAGS: Set<String> =
        setOf(
            RULESET_GEOSITE_CN,
            RULESET_GEOIP_CN,
            RULESET_GEOSITE_AI,
        )

    const val DEFAULT_URL_TEST = "https://www.gstatic.com/generate_204"
    const val DEFAULT_FAKEIP_V4 = "198.18.0.0/15"
    const val DEFAULT_FAKEIP_V6 = "fc00::/18"
    const val DEFAULT_TUN_IPV4 = "172.19.0.1/30"
    const val DEFAULT_TUN_IPV6 = "fdfe:dcba:9876::1/126"
    const val DEFAULT_MIXED_PORT = 7890
    const val DEFAULT_ANDROID_TUN_MTU = 1500
    const val MIN_TUN_MTU = 576

    const val BACKUP_SCHEMA_VERSION = 1
    const val BACKUP_EXPORT_MODE_REDACTED = "redacted"
    const val BACKUP_EXPORT_MODE_WITH_CREDENTIALS = "with_credentials"

    const val APP_CONFIG_SCHEMA_VERSION = 1

    const val LANGUAGE_SYSTEM = "system"
    const val LANGUAGE_ZH_CN = "zh-CN"
    const val LANGUAGE_EN = "en"
    const val LANGUAGE_JA = "ja"

    const val LOG_FILE_MAX_BYTES = 10L * 1024 * 1024
    const val LOG_MAX_FILE_COUNT = 5
    const val MAX_LOG_TOTAL_BYTES = LOG_FILE_MAX_BYTES * LOG_MAX_FILE_COUNT
    const val LOG_RETENTION_DAYS = 7
    const val LOG_RING_BUFFER_CAPACITY = 1000

    const val MAX_RULESET_DISK_BYTES = 32L * 1024 * 1024
    const val MAX_DIAGNOSTIC_BUNDLE_BYTES = 20L * 1024 * 1024
    const val MAX_SUBSCRIPTION_BODY_BYTES = 4L * 1024 * 1024

    const val NOTIFICATION_THROTTLE_MS = 2000L
    const val TARGET_PSS_LIMIT_BYTES = 100L * 1024 * 1024
}
