package io.github.shiyang1026.tsubasax.vpn.bridge

class ReflectiveLibTsubasaBridge(
    private val packageName: String = DEFAULT_GOMOBILE_PACKAGE,
    private val classLoader: ClassLoader =
        ReflectiveLibTsubasaBridge::class.java.classLoader ?: ClassLoader.getSystemClassLoader(),
) : CoreRuntimeBridge,
    CoreSsotBridge {
    private val bindingClasses: GomobileBindingClasses? by lazy {
        GomobileBindingClasses.tryLoad(packageName, classLoader)
    }

    private val proxyFactory: ReflectivePlatformProxyFactory? by lazy {
        bindingClasses?.let { ReflectivePlatformProxyFactory(it) }
    }

    override val isNativeCoreAvailable: Boolean
        get() = bindingClasses != null

    override fun setup(options: CoreSetupOptions) {
        val classes = requireBindings()
        val goOptions = requireNotNull(proxyFactory).createSetupOptions(options)
        ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "setup",
            parameterTypes = arrayOf(classes.setupOptionsClass),
            args = arrayOf(goOptions),
        )
    }

    override fun checkConfig(configJson: String) {
        val classes = requireBindings()
        ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "checkConfig",
            parameterTypes = arrayOf(String::class.java),
            args = arrayOf(configJson),
        )
    }

    override fun newService(
        configJson: String,
        platform: CorePlatformAdapter?,
    ): ManagedCoreService {
        val classes = requireBindings()
        val platformProxy = platform?.let { requireNotNull(proxyFactory).createPlatformProxy(it) }
        val rawService =
            ReflectiveBridgeInvoker.invokeStatic(
                targetClass = classes.libClass,
                methodName = "newService",
                parameterTypes = arrayOf(String::class.java, classes.platformInterfaceClass),
                args = arrayOf(configJson, platformProxy),
            ) ?: throw CoreBridgeException("Libtsubasax.newService returned null")
        return ReflectiveCoreService(rawService)
    }

    override fun freeOSMemory() {
        val classes = bindingClasses ?: return
        ReflectiveBridgeInvoker.invokeStatic(classes.libClass, "freeOSMemory")
    }

    override fun handleMemoryPressure(level: Int) {
        val classes = bindingClasses ?: return
        ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "handleMemoryPressure",
            parameterTypes = arrayOf(Int::class.javaPrimitiveType!!),
            args = arrayOf(level),
        )
    }

    override fun readProcessFootprint(): Long {
        val classes = bindingClasses ?: return 0L
        val raw = ReflectiveBridgeInvoker.invokeStatic(classes.libClass, "readProcessFootprint")
        return (raw as? Number)?.toLong() ?: 0L
    }

    override fun version(): String {
        val classes = bindingClasses ?: return UNAVAILABLE_VERSION
        return ReflectiveBridgeInvoker.invokeStatic(classes.libClass, "version") as? String ?: ""
    }

    override fun buildCoreProfileJson(requestJson: String): String =
        invokeHeavySsotCall { invokeStaticString("buildCoreProfileJSON", requestJson) }

    override fun buildDelayProbeProfileJson(requestJson: String): String =
        invokeStaticString("buildDelayProbeProfileJSON", requestJson)

    override fun exportConfigBackupJson(requestJson: String): String =
        invokeHeavySsotCall { invokeStaticString("exportConfigBackupJSON", requestJson) }

    override fun validateConfigBackupJson(backupJson: String): String =
        invokeHeavySsotCall { invokeStaticString("validateConfigBackupJSON", backupJson) }

    override fun parseTsubasaUriJson(raw: String): String = invokeStaticString("parseTsubasaURIJSON", raw)

    override fun parseTsubasaSubscriptionJson(raw: ByteArray): String {
        val classes = requireBindings()
        return ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "parseTsubasaSubscriptionJSON",
            parameterTypes = arrayOf(ByteArray::class.java),
            args = arrayOf(raw),
        ) as? String ?: ""
    }

    override fun validateTsubasaNodeJson(nodeJson: String): String =
        invokeStaticString("validateTsubasaNodeJSON", nodeJson)

    override fun formatTsubasaUriJson(nodeJson: String): String = invokeStaticString("formatTsubasaURIJSON", nodeJson)

    override fun deriveTsubasaPsk(password: String): String =
        invokeHeavySsotCall { invokeStaticString("deriveTsubasaPSK", password) }

    override fun ensureBaselineRulesets(dir: String): String =
        invokeHeavySsotCall { invokeStaticString("ensureBaselineRulesets", dir) }

    override fun syncRulesetsJson(requestJson: String): String =
        invokeHeavySsotCall { invokeStaticString("syncRulesetsJSON", requestJson) }

    override fun deleteCustomRuleset(
        dir: String,
        tag: String,
    ) {
        val classes = requireBindings()
        ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "deleteCustomRuleset",
            parameterTypes = arrayOf(String::class.java, String::class.java),
            args = arrayOf(dir, tag),
        )
    }

    override fun validateSrs(data: ByteArray) {
        val classes = requireBindings()
        ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = "validateSRS",
            parameterTypes = arrayOf(ByteArray::class.java),
            args = arrayOf(data),
        )
    }

    override fun validateAndCompileRuleSet(
        data: ByteArray,
        format: String,
    ): ByteArray {
        val classes = requireBindings()
        val result =
            ReflectiveBridgeInvoker.invokeStatic(
                targetClass = classes.libClass,
                methodName = "validateAndCompileRuleSet",
                parameterTypes = arrayOf(ByteArray::class.java, String::class.java),
                args = arrayOf(data, format),
            )
        return result as? ByteArray ?: ByteArray(0)
    }

    // Reclaim transient Go heap spans after high-allocation SSOT calls (rulesets, Argon2id, profile build).
    private inline fun <T> invokeHeavySsotCall(block: () -> T): T =
        try {
            block()
        } finally {
            try {
                freeOSMemory()
            } catch (_: CoreBridgeException) {
                // Best-effort OS page release; must never mask caller result or error.
            }
        }

    private fun invokeStaticString(
        methodName: String,
        arg: String,
    ): String {
        val classes = requireBindings()
        return ReflectiveBridgeInvoker.invokeStatic(
            targetClass = classes.libClass,
            methodName = methodName,
            parameterTypes = arrayOf(String::class.java),
            args = arrayOf(arg),
        ) as? String ?: ""
    }

    private fun requireBindings(): GomobileBindingClasses =
        bindingClasses ?: throw CoreBridgeUnavailableException(
            "Native libtsubasax.aar is not packaged ($packageName.Libtsubasax not found)",
        )

    companion object {
        const val DEFAULT_GOMOBILE_PACKAGE = "io.github.shiyang1026.tsubasax.libtsubasax"
        const val UNAVAILABLE_VERSION = "core-unavailable"
    }
}
