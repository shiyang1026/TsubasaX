package io.github.shiyang1026.tsubasax.vpn.bridge

import java.util.Locale

internal class ReflectiveCoreService(
    private val boxService: Any,
) : ManagedCoreService {
    override fun start() {
        ReflectiveBridgeInvoker.invokeInstance(boxService, "start")
    }

    override fun close() {
        ReflectiveBridgeInvoker.invokeInstance(boxService, "close")
    }

    override fun closeIdleConnections() {
        ReflectiveBridgeInvoker.invokeInstance(boxService, "closeIdleConnections")
    }

    override fun handleMemoryPressure(level: Int) {
        ReflectiveBridgeInvoker.invokeInstance(
            target = boxService,
            methodName = "handleMemoryPressure",
            parameterTypes = arrayOf(Int::class.javaPrimitiveType!!),
            args = arrayOf(level),
        )
    }

    override fun resetNetwork() {
        ReflectiveBridgeInvoker.invokeInstance(boxService, "resetNetwork")
    }

    override fun statusSnapshotJson(): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(boxService, "statusSnapshotJSON"),
        )

    override fun groupsSnapshotJson(): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(boxService, "groupsSnapshotJSON"),
        )

    override fun connectionsSnapshotJson(limit: Int): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "connectionsSnapshotJSON",
                parameterTypes = arrayOf(Int::class.javaPrimitiveType!!),
                args = arrayOf(limit),
            ),
        )

    override fun setOutboundMode(mode: String) {
        ReflectiveBridgeInvoker.invokeInstance(
            target = boxService,
            methodName = "setOutboundMode",
            parameterTypes = arrayOf(String::class.java),
            args = arrayOf(mode),
        )
    }

    override fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ) {
        ReflectiveBridgeInvoker.invokeInstance(
            target = boxService,
            methodName = "selectOutbound",
            parameterTypes = arrayOf(String::class.java, String::class.java),
            args = arrayOf(groupTag, outboundTag),
        )
    }

    override fun closeConnection(id: String) {
        ReflectiveBridgeInvoker.invokeInstance(
            target = boxService,
            methodName = "closeConnection",
            parameterTypes = arrayOf(String::class.java),
            args = arrayOf(id),
        )
    }

    override fun closeAllConnections() {
        ReflectiveBridgeInvoker.invokeInstance(boxService, "closeAllConnections")
    }

    override fun closeMatchingConnectionsJson(requestJson: String): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "closeMatchingConnectionsJSON",
                parameterTypes = arrayOf(String::class.java),
                args = arrayOf(requestJson),
            ),
        )

    override fun urlTestOutbound(
        tag: String,
        testUrl: String,
        timeoutMs: Int,
    ): Int {
        val result =
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "urlTestOutbound",
                parameterTypes = arrayOf(String::class.java, String::class.java, Int::class.javaPrimitiveType!!),
                args = arrayOf(tag, testUrl, timeoutMs),
            )
        return (result as? Number)?.toInt() ?: 0
    }

    override fun urlTestGroupJson(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int,
    ): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "urlTestGroupJSON",
                parameterTypes = arrayOf(String::class.java, String::class.java, Int::class.javaPrimitiveType!!),
                args = arrayOf(groupTag, testUrl, timeoutMs),
            ),
        )

    override fun tryRuleJson(
        domain: String,
        ip: String,
        network: String,
        process: String,
        port: Int,
    ): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "tryRuleJSON",
                parameterTypes =
                    arrayOf(
                        String::class.java,
                        String::class.java,
                        String::class.java,
                        String::class.java,
                        Int::class.javaPrimitiveType!!,
                    ),
                args = arrayOf(domain, ip, network, process, port),
            ),
        )

    override fun dnsDecisionsJson(limit: Int): String =
        ReflectiveBridgeInvoker.toUtf8String(
            ReflectiveBridgeInvoker.invokeInstance(
                target = boxService,
                methodName = "dnsDecisionsJSON",
                parameterTypes = arrayOf(Int::class.javaPrimitiveType!!),
                args = arrayOf(limit),
            ),
        )

    override fun invokeControlRoute(
        method: String,
        pathAndQuery: String,
        bodyJson: String,
    ): String {
        val hasInvoke =
            hasPublicMethod(
                boxService.javaClass,
                "invokeControlRoute",
                String::class.java,
                String::class.java,
                String::class.java,
            )
        if (hasInvoke) {
            return ReflectiveBridgeInvoker.toUtf8String(
                ReflectiveBridgeInvoker.invokeInstance(
                    target = boxService,
                    methodName = "invokeControlRoute",
                    parameterTypes = arrayOf(String::class.java, String::class.java, String::class.java),
                    args = arrayOf(method, pathAndQuery, bodyJson),
                ),
            )
        }
        // Fallback for older AAR builds that only expose GET-only queryControlRoute(pathAndQuery).
        if (method.trim().uppercase(Locale.ROOT) == "GET" &&
            hasPublicMethod(boxService.javaClass, "queryControlRoute", String::class.java)
        ) {
            return ReflectiveBridgeInvoker.toUtf8String(
                ReflectiveBridgeInvoker.invokeInstance(
                    target = boxService,
                    methodName = "queryControlRoute",
                    parameterTypes = arrayOf(String::class.java),
                    args = arrayOf(pathAndQuery),
                ),
            )
        }
        throw CoreBridgeException("Go core AAR does not support control route $method $pathAndQuery")
    }

    private fun hasPublicMethod(
        clazz: Class<*>,
        name: String,
        vararg parameterTypes: Class<*>,
    ): Boolean =
        try {
            clazz.getMethod(name, *parameterTypes)
            true
        } catch (_: NoSuchMethodException) {
            false
        }
}
