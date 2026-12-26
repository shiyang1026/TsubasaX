package io.github.shiyang1026.tsubasax.vpn

import android.content.pm.PackageManager
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreTunOptions

interface VpnBuilderTarget {
    fun setSession(session: String)

    fun setMtu(mtu: Int)

    fun addAddress(
        address: String,
        prefixLength: Int,
    )

    fun addDnsServer(address: String)

    fun addRoute(
        address: String,
        prefixLength: Int,
    )

    @Throws(PackageManager.NameNotFoundException::class)
    fun addAllowedApplication(packageName: String)

    @Throws(PackageManager.NameNotFoundException::class)
    fun addDisallowedApplication(packageName: String)

    fun setMetered(isMetered: Boolean)

    fun setHttpProxy(
        host: String,
        port: Int,
    )
}

data class ResolvedTunPerApp(
    val allowedPackages: List<String>,
    val disallowedPackages: List<String>,
)

object VpnBuilderConfigurator {
    private const val SESSION_NAME = "TsubasaX"
    private const val MAX_TCP_PORT = 65535

    fun resolvePerApp(
        includePackages: List<String>,
        excludePackages: List<String>,
        selfPackageName: String,
    ): ResolvedTunPerApp {
        val selfPkg = selfPackageName.trim()
        val normalizedInclude =
            includePackages
                .asSequence()
                .map { it.trim() }
                .filter { it.isNotEmpty() && it != selfPkg }
                .distinct()
                .toList()

        // Allow-list and disallow-list are mutually exclusive in VpnService.Builder.
        if (normalizedInclude.isNotEmpty()) {
            return ResolvedTunPerApp(
                allowedPackages = normalizedInclude,
                disallowedPackages = emptyList(),
            )
        }

        val normalizedExclude = LinkedHashSet<String>()
        for (pkg in excludePackages) {
            val trimmed = pkg.trim()
            if (trimmed.isNotEmpty()) {
                normalizedExclude.add(trimmed)
            }
        }
        if (selfPkg.isNotEmpty()) {
            normalizedExclude.add(selfPkg)
        }
        return ResolvedTunPerApp(
            allowedPackages = emptyList(),
            disallowedPackages = normalizedExclude.toList(),
        )
    }

    fun configure(
        target: VpnBuilderTarget,
        options: CoreTunOptions,
        selfPackageName: String,
        sdkInt: Int = Build.VERSION.SDK_INT,
        onPackageNotFound: (String) -> Unit = {},
    ) {
        target.setSession(SESSION_NAME)
        val effectiveMtu =
            if (options.mtu >= TsubasaConstants.MIN_TUN_MTU) {
                options.mtu
            } else {
                TsubasaConstants.DEFAULT_ANDROID_TUN_MTU
            }
        target.setMtu(effectiveMtu)

        for (addr in options.inet4Addresses) {
            target.addAddress(addr.address, addr.prefix)
        }
        for (addr in options.inet6Addresses) {
            target.addAddress(addr.address, addr.prefix)
        }
        for (dns in options.dnsServers) {
            val trimmed = dns.trim()
            if (trimmed.isNotEmpty()) {
                target.addDnsServer(trimmed)
            }
        }

        if (options.autoRoute) {
            // Go libtsubasax pre-computes excluded CIDR intervals into routeRanges; applying addRoute
            // directly works identically across API 26-36 without conflicting with excludeRoute.
            for (route in options.inet4RouteRanges) {
                target.addRoute(route.address, route.prefix)
            }
            for (route in options.inet6RouteRanges) {
                target.addRoute(route.address, route.prefix)
            }
        }

        applyPerAppRules(
            target = target,
            perApp = resolvePerApp(options.includePackages, options.excludePackages, selfPackageName),
            selfPackageName = selfPackageName,
            onPackageNotFound = onPackageNotFound,
        )

        if (sdkInt >= Build.VERSION_CODES.Q) {
            target.setMetered(false)
            val host = options.httpProxyServer.trim()
            if (options.httpProxyEnabled && host.isNotEmpty() && options.httpProxyPort in 1..MAX_TCP_PORT) {
                target.setHttpProxy(host, options.httpProxyPort)
            }
        }
    }

    private fun applyPerAppRules(
        target: VpnBuilderTarget,
        perApp: ResolvedTunPerApp,
        selfPackageName: String,
        onPackageNotFound: (String) -> Unit,
    ) {
        if (perApp.allowedPackages.isNotEmpty()) {
            var addedCount = 0
            for (pkg in perApp.allowedPackages) {
                try {
                    target.addAllowedApplication(pkg)
                    addedCount++
                } catch (_: PackageManager.NameNotFoundException) {
                    onPackageNotFound(pkg)
                }
            }
            if (addedCount > 0) {
                return
            }
            // All whitelisted apps were uninstalled; disallow self to prevent global TUN capture loopback.
            val selfPkg = selfPackageName.trim()
            if (selfPkg.isNotEmpty()) {
                try {
                    target.addDisallowedApplication(selfPkg)
                } catch (_: PackageManager.NameNotFoundException) {
                    onPackageNotFound(selfPkg)
                }
            }
            return
        }
        for (pkg in perApp.disallowedPackages) {
            try {
                target.addDisallowedApplication(pkg)
            } catch (_: PackageManager.NameNotFoundException) {
                onPackageNotFound(pkg)
            }
        }
    }
}

internal class AndroidVpnBuilderTarget(
    private val builder: VpnService.Builder,
) : VpnBuilderTarget {
    override fun setSession(session: String) {
        builder.setSession(session)
    }

    override fun setMtu(mtu: Int) {
        builder.setMtu(mtu)
    }

    override fun addAddress(
        address: String,
        prefixLength: Int,
    ) {
        builder.addAddress(address, prefixLength)
    }

    override fun addDnsServer(address: String) {
        builder.addDnsServer(address)
    }

    override fun addRoute(
        address: String,
        prefixLength: Int,
    ) {
        builder.addRoute(address, prefixLength)
    }

    @Throws(PackageManager.NameNotFoundException::class)
    override fun addAllowedApplication(packageName: String) {
        builder.addAllowedApplication(packageName)
    }

    @Throws(PackageManager.NameNotFoundException::class)
    override fun addDisallowedApplication(packageName: String) {
        builder.addDisallowedApplication(packageName)
    }

    override fun setMetered(isMetered: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(isMetered)
        }
    }

    override fun setHttpProxy(
        host: String,
        port: Int,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setHttpProxy(ProxyInfo.buildDirectProxy(host, port))
        }
    }
}
