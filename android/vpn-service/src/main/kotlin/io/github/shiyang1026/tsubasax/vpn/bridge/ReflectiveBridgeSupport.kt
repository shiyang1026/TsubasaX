package io.github.shiyang1026.tsubasax.vpn.bridge

import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.lang.reflect.Proxy
import java.nio.charset.StandardCharsets

internal data class GomobileBindingClasses(
    val packageName: String,
    val classLoader: ClassLoader,
    val libClass: Class<*>,
    val setupOptionsClass: Class<*>,
    val platformInterfaceClass: Class<*>,
    val tunOptionsClass: Class<*>,
    val interfaceUpdateListenerClass: Class<*>,
    val networkInterfaceClass: Class<*>,
    val networkInterfaceIteratorClass: Class<*>,
    val stringIteratorClass: Class<*>,
    val routePrefixIteratorClass: Class<*>,
    val routePrefixClass: Class<*>,
) {
    companion object {
        fun tryLoad(
            packageName: String,
            classLoader: ClassLoader,
        ): GomobileBindingClasses? =
            try {
                GomobileBindingClasses(
                    packageName = packageName,
                    classLoader = classLoader,
                    libClass = Class.forName("$packageName.Libtsubasax", false, classLoader),
                    setupOptionsClass = Class.forName("$packageName.SetupOptions", false, classLoader),
                    platformInterfaceClass = Class.forName("$packageName.PlatformInterface", false, classLoader),
                    tunOptionsClass = Class.forName("$packageName.TunOptions", false, classLoader),
                    interfaceUpdateListenerClass =
                        Class.forName("$packageName.InterfaceUpdateListener", false, classLoader),
                    networkInterfaceClass = Class.forName("$packageName.NetworkInterface", false, classLoader),
                    networkInterfaceIteratorClass =
                        Class.forName("$packageName.NetworkInterfaceIterator", false, classLoader),
                    stringIteratorClass = Class.forName("$packageName.StringIterator", false, classLoader),
                    routePrefixIteratorClass = Class.forName("$packageName.RoutePrefixIterator", false, classLoader),
                    routePrefixClass = Class.forName("$packageName.RoutePrefix", false, classLoader),
                )
            } catch (_: ClassNotFoundException) {
                null
            } catch (_: LinkageError) {
                null
            }
    }
}

internal object ReflectiveBridgeInvoker {
    fun invokeStatic(
        targetClass: Class<*>,
        methodName: String,
        parameterTypes: Array<Class<*>> = emptyArray(),
        args: Array<Any?> = emptyArray(),
    ): Any? = invoke(targetClass, null, methodName, parameterTypes, args)

    fun invokeInstance(
        target: Any,
        methodName: String,
        parameterTypes: Array<Class<*>> = emptyArray(),
        args: Array<Any?> = emptyArray(),
    ): Any? = invoke(target.javaClass, target, methodName, parameterTypes, args)

    // Resolving methods on the public gomobile interface avoids IllegalAccessException on private proxy* classes.
    fun invokeOn(
        declaringClass: Class<*>,
        target: Any,
        methodName: String,
        parameterTypes: Array<Class<*>> = emptyArray(),
        args: Array<Any?> = emptyArray(),
    ): Any? = invoke(declaringClass, target, methodName, parameterTypes, args)

    fun toUtf8String(raw: Any?): String {
        val bytes = raw as? ByteArray ?: return ""
        return String(bytes, StandardCharsets.UTF_8)
    }

    private fun invoke(
        targetClass: Class<*>,
        receiver: Any?,
        methodName: String,
        parameterTypes: Array<Class<*>>,
        args: Array<Any?>,
    ): Any? =
        try {
            val method = targetClass.getMethod(methodName, *parameterTypes)
            method.invoke(receiver, *args)
        } catch (ex: InvocationTargetException) {
            val cause = ex.targetException ?: ex
            if (cause is CoreBridgeException) {
                throw cause
            }
            throw CoreBridgeException(
                message = "Go core call ${targetClass.simpleName}.$methodName failed: ${cause.message}",
                cause = cause,
            )
        } catch (ex: ReflectiveOperationException) {
            throw CoreBridgeException(
                message = "Failed to bind ${targetClass.simpleName}.$methodName: ${ex.message}",
                cause = ex,
            )
        }
}

internal class ReflectivePlatformProxyFactory(
    private val classes: GomobileBindingClasses,
) {
    fun createSetupOptions(options: CoreSetupOptions): Any {
        val instance =
            try {
                classes.setupOptionsClass.getDeclaredConstructor().newInstance()
            } catch (ex: ReflectiveOperationException) {
                throw CoreBridgeException("Failed to instantiate SetupOptions: ${ex.message}", ex)
            }
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setBasePath",
            arrayOf(String::class.java),
            arrayOf(options.basePath),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setWorkingPath",
            arrayOf(String::class.java),
            arrayOf(options.workingPath),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setTempPath",
            arrayOf(String::class.java),
            arrayOf(options.tempPath),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setFixAndroidStack",
            arrayOf(Boolean::class.javaPrimitiveType!!),
            arrayOf(options.fixAndroidStack),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setMemoryLimitBytes",
            arrayOf(Long::class.javaPrimitiveType!!),
            arrayOf(options.memoryLimitBytes),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setGCPercent",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(options.gcPercent),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setMaxProcs",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(options.maxProcs),
        )
        return instance
    }

    fun createPlatformProxy(adapter: CorePlatformAdapter): Any {
        val listenerWrappers = HashMap<Any, CoreInterfaceUpdateListener>()
        return Proxy.newProxyInstance(
            classes.classLoader,
            arrayOf(classes.platformInterfaceClass),
        ) { proxy, method, rawArgs ->
            handleObjectMethod(proxy, method, rawArgs)
                ?: dispatchPlatformMethod(adapter, listenerWrappers, method, rawArgs)
        }
    }

    private fun dispatchPlatformMethod(
        adapter: CorePlatformAdapter,
        listenerWrappers: MutableMap<Any, CoreInterfaceUpdateListener>,
        method: Method,
        rawArgs: Array<Any?>?,
    ): Any? =
        when (method.name) {
            "usePlatformAutoDetectInterfaceControl" -> adapter.usePlatformAutoDetectInterfaceControl()
            "autoDetectInterfaceControl" -> {
                val fd = (rawArgs?.firstOrNull() as? Number)?.toInt() ?: -1
                adapter.autoDetectInterfaceControl(fd)
                null
            }

            "openTun" -> {
                val goOptions = rawArgs?.firstOrNull()
                val parsed = parseTunOptions(goOptions)
                adapter.openTun(parsed)
            }

            "startDefaultInterfaceMonitor" -> {
                val rawListener = rawArgs?.firstOrNull()
                if (rawListener != null) {
                    val wrapped =
                        listenerWrappers.getOrPut(rawListener) { wrapInterfaceUpdateListener(rawListener) }
                    adapter.startDefaultInterfaceMonitor(wrapped)
                }
                null
            }

            "closeDefaultInterfaceMonitor" -> {
                val rawListener = rawArgs?.firstOrNull()
                val wrapped =
                    if (rawListener != null) {
                        listenerWrappers.remove(rawListener) ?: wrapInterfaceUpdateListener(rawListener)
                    } else {
                        null
                    }
                if (wrapped != null) {
                    adapter.closeDefaultInterfaceMonitor(wrapped)
                }
                null
            }

            "getInterfaces" -> createNetworkInterfaceIteratorProxy(adapter.getInterfaces())
            "underNetworkExtension" -> adapter.underNetworkExtension()
            "includeAllNetworks" -> adapter.includeAllNetworks()
            "clearDNSCache" -> {
                adapter.clearDNSCache()
                null
            }

            "writeLog" -> {
                val level = (rawArgs?.getOrNull(0) as? Number)?.toInt() ?: 0
                val message = rawArgs?.getOrNull(1)?.toString().orEmpty()
                adapter.writeLog(level, message)
                null
            }

            else -> throw CoreBridgeException("Unexpected PlatformInterface method: ${method.name}")
        }

    private fun wrapInterfaceUpdateListener(rawListener: Any): CoreInterfaceUpdateListener =
        CoreInterfaceUpdateListener { interfaceName, interfaceIndex, isExpensive, isConstrained ->
            ReflectiveBridgeInvoker.invokeOn(
                declaringClass = classes.interfaceUpdateListenerClass,
                target = rawListener,
                methodName = "updateDefaultInterface",
                parameterTypes =
                    arrayOf(
                        String::class.java,
                        Int::class.javaPrimitiveType!!,
                        Boolean::class.javaPrimitiveType!!,
                        Boolean::class.javaPrimitiveType!!,
                    ),
                args = arrayOf(interfaceName, interfaceIndex, isExpensive, isConstrained),
            )
        }

    private fun parseTunOptions(rawOptions: Any?): CoreTunOptions {
        if (rawOptions == null) {
            return CoreTunOptions()
        }
        val tunOpts = classes.tunOptionsClass
        val dnsIterator = ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getDNSServerAddress")
        return CoreTunOptions(
            inet4Addresses =
                collectRoutePrefixes(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getInet4Address")),
            inet6Addresses =
                collectRoutePrefixes(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getInet6Address")),
            dnsServers = collectStrings(dnsIterator),
            mtu = (ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getMTU") as? Number)?.toInt() ?: 0,
            autoRoute = ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getAutoRoute") as? Boolean ?: false,
            strictRoute =
                ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getStrictRoute") as? Boolean ?: false,
            inet4RouteRanges =
                collectRoutePrefixes(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getInet4RouteRange")),
            inet6RouteRanges =
                collectRoutePrefixes(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getInet6RouteRange")),
            includePackages =
                collectStrings(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getIncludePackage")),
            excludePackages =
                collectStrings(ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getExcludePackage")),
            httpProxyEnabled =
                ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "isHTTPProxyEnabled") as? Boolean ?: false,
            httpProxyServer =
                ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getHTTPProxyServer") as? String ?: "",
            httpProxyPort =
                (ReflectiveBridgeInvoker.invokeOn(tunOpts, rawOptions, "getHTTPProxyServerPort") as? Number)?.toInt()
                    ?: 0,
        )
    }

    private fun collectStrings(iterator: Any?): List<String> {
        if (iterator == null) return emptyList()
        val iterClass = classes.stringIteratorClass
        val result = ArrayList<String>()
        while (ReflectiveBridgeInvoker.invokeOn(iterClass, iterator, "hasNext") as? Boolean == true) {
            val next = ReflectiveBridgeInvoker.invokeOn(iterClass, iterator, "next") as? String
            if (!next.isNullOrEmpty()) {
                result.add(next)
            }
        }
        return result
    }

    private fun collectRoutePrefixes(iterator: Any?): List<CoreRoutePrefix> {
        if (iterator == null) return emptyList()
        val iterClass = classes.routePrefixIteratorClass
        val prefixClass = classes.routePrefixClass
        val result = ArrayList<CoreRoutePrefix>()
        while (ReflectiveBridgeInvoker.invokeOn(iterClass, iterator, "hasNext") as? Boolean == true) {
            val item = ReflectiveBridgeInvoker.invokeOn(iterClass, iterator, "next")
            val address = item?.let { ReflectiveBridgeInvoker.invokeOn(prefixClass, it, "address") as? String }
            val prefix =
                item?.let { (ReflectiveBridgeInvoker.invokeOn(prefixClass, it, "prefix") as? Number)?.toInt() }
            if (!address.isNullOrEmpty() && prefix != null) {
                result.add(CoreRoutePrefix(address = address, prefix = prefix))
            }
        }
        return result
    }

    private fun createStringIteratorProxy(values: List<String>): Any {
        var index = 0
        return Proxy.newProxyInstance(
            classes.classLoader,
            arrayOf(classes.stringIteratorClass),
        ) { proxy, method, rawArgs ->
            handleObjectMethod(proxy, method, rawArgs)
                ?: when (method.name) {
                    "len" -> values.size
                    "hasNext" -> index < values.size
                    "next" -> if (index < values.size) values[index++] else ""
                    else -> throw CoreBridgeException("Unexpected StringIterator method: ${method.name}")
                }
        }
    }

    private fun createNetworkInterfaceIteratorProxy(items: List<CoreNetworkInterface>): Any {
        var index = 0
        return Proxy.newProxyInstance(
            classes.classLoader,
            arrayOf(classes.networkInterfaceIteratorClass),
        ) { proxy, method, rawArgs ->
            handleObjectMethod(proxy, method, rawArgs)
                ?: when (method.name) {
                    "hasNext" -> index < items.size
                    "next" -> if (index < items.size) toGoNetworkInterface(items[index++]) else null
                    else -> throw CoreBridgeException("Unexpected NetworkInterfaceIterator method: ${method.name}")
                }
        }
    }

    private fun toGoNetworkInterface(item: CoreNetworkInterface): Any {
        val instance =
            try {
                classes.networkInterfaceClass.getDeclaredConstructor().newInstance()
            } catch (ex: ReflectiveOperationException) {
                throw CoreBridgeException("Failed to instantiate NetworkInterface: ${ex.message}", ex)
            }
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setIndex",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(item.index),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setMTU",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(item.mtu),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setName",
            arrayOf(String::class.java),
            arrayOf(item.name),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setAddresses",
            arrayOf(classes.stringIteratorClass),
            arrayOf(createStringIteratorProxy(item.addresses)),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setFlags",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(item.flags),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setType",
            arrayOf(Int::class.javaPrimitiveType!!),
            arrayOf(item.type),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setDNSServer",
            arrayOf(classes.stringIteratorClass),
            arrayOf(createStringIteratorProxy(item.dnsServers)),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setGateway",
            arrayOf(classes.stringIteratorClass),
            arrayOf(createStringIteratorProxy(item.gateways)),
        )
        ReflectiveBridgeInvoker.invokeInstance(
            instance,
            "setMetered",
            arrayOf(Boolean::class.javaPrimitiveType!!),
            arrayOf(item.metered),
        )
        return instance
    }

    private fun handleObjectMethod(
        proxy: Any,
        method: Method,
        rawArgs: Array<Any?>?,
    ): Any? =
        when (method.name) {
            "equals" -> proxy === rawArgs?.firstOrNull()
            "hashCode" -> System.identityHashCode(proxy)
            "toString" -> "${method.declaringClass.simpleName}@${Integer.toHexString(System.identityHashCode(proxy))}"
            else -> null
        }
}
