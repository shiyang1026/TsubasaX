package io.github.shiyang1026.tsubasax.ui.navigation

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.QueryStats
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.windowsizeclass.WindowWidthSizeClass
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import io.github.shiyang1026.tsubasax.AppContainer
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.locale.AppLocaleManager
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.home.HomeScreen
import io.github.shiyang1026.tsubasax.ui.machines.MachinesScreen
import io.github.shiyang1026.tsubasax.ui.nodes.NodesScreen
import io.github.shiyang1026.tsubasax.ui.nodes.formatNodeLookSummary
import io.github.shiyang1026.tsubasax.ui.observability.ObservabilityScreen
import io.github.shiyang1026.tsubasax.ui.settings.BackupMigrationScreen
import io.github.shiyang1026.tsubasax.ui.settings.KeepAliveAndMaintenanceScreen
import io.github.shiyang1026.tsubasax.ui.settings.NetworkDnsProtocolScreen
import io.github.shiyang1026.tsubasax.ui.settings.OnboardingOverlay
import io.github.shiyang1026.tsubasax.ui.settings.PerAppProxyScreen
import io.github.shiyang1026.tsubasax.ui.settings.RulesAndRuleSetsScreen
import io.github.shiyang1026.tsubasax.ui.settings.SettingsDestination
import io.github.shiyang1026.tsubasax.ui.settings.SettingsScreen
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXTheme
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainViewModel
import io.github.shiyang1026.tsubasax.ui.viewmodel.PendingForceSwitch
import io.github.shiyang1026.tsubasax.ui.viewmodel.PendingUriImport

enum class TopLevelTab(
    val labelRes: Int,
    val icon: ImageVector,
) {
    HOME(R.string.tab_home, Icons.Filled.Home),
    NODES(R.string.tab_nodes, Icons.Filled.Dns),
    MACHINES(R.string.tab_machines, Icons.Filled.Devices),
    OBSERVABILITY(R.string.tab_observability, Icons.Filled.QueryStats),
    SETTINGS(R.string.tab_settings, Icons.Filled.Settings),
}

@Composable
fun TsubasaXAppRoot(
    viewModel: MainViewModel,
    container: AppContainer,
    widthSizeClass: WindowWidthSizeClass,
    onToggleConnection: () -> Unit,
    onEnableMeshAndConnect: () -> Unit,
    onRetryVpnPermission: () -> Unit,
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val lifecycleOwner = LocalLifecycleOwner.current
    val baseContext = LocalContext.current
    val localizedContext =
        remember(baseContext, uiState.config.appLanguage) {
            AppLocaleManager.wrapLocalizedContext(baseContext, uiState.config.appLanguage)
        }

    // Sync system Per-App Language on API 33+ once config loads, without emitting a spurious change log.
    LaunchedEffect(uiState.configLoaded, uiState.config.appLanguage) {
        if (uiState.configLoaded) {
            AppLocaleManager.applyLanguage(
                context = baseContext,
                languagePreference = uiState.config.appLanguage,
                previousLanguage = uiState.config.appLanguage,
                emitLog = false,
            )
        }
    }

    // Follows repeatOnLifecycle(STARTED) so UI performs zero background polling when app is not visible.
    LaunchedEffect(lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            viewModel.startForegroundPolling()
            try {
                kotlinx.coroutines.awaitCancellation()
            } finally {
                viewModel.stopForegroundPolling()
            }
        }
    }

    CompositionLocalProvider(
        LocalContext provides localizedContext,
        LocalConfiguration provides localizedContext.resources.configuration,
    ) {
        TsubasaXAppThemedContent(
            uiState = uiState,
            viewModel = viewModel,
            container = container,
            widthSizeClass = widthSizeClass,
            onToggleConnection = onToggleConnection,
            onEnableMeshAndConnect = onEnableMeshAndConnect,
            onRetryVpnPermission = onRetryVpnPermission,
            onUpdateAppLanguage = { targetLanguage ->
                AppLocaleManager.applyLanguage(
                    context = baseContext,
                    languagePreference = targetLanguage,
                    previousLanguage = uiState.config.appLanguage,
                    emitLog = true,
                )
                viewModel.updateAppLanguage(targetLanguage)
            },
        )
    }
}

@Composable
private fun TsubasaXAppThemedContent(
    uiState: MainUiState,
    viewModel: MainViewModel,
    container: AppContainer,
    widthSizeClass: WindowWidthSizeClass,
    onToggleConnection: () -> Unit,
    onEnableMeshAndConnect: () -> Unit,
    onRetryVpnPermission: () -> Unit,
    onUpdateAppLanguage: (String) -> Unit,
) {
    TsubasaXTheme(
        themeMode = uiState.config.themeMode,
        dynamicColor = uiState.config.dynamicColor,
    ) {
        var currentTab by rememberSaveable { mutableStateOf(TopLevelTab.HOME) }
        if (uiState.configLoaded && !uiState.config.onboardingCompleted) {
            OnboardingOverlay(
                onCompleteAndGoHome = {
                    currentTab = TopLevelTab.HOME
                    viewModel.completeOnboarding()
                },
                onCompleteAndGoNodes = {
                    currentTab = TopLevelTab.NODES
                    viewModel.completeOnboarding()
                },
            )
        } else {
            MainAppShell(
                currentTab = currentTab,
                onSelectTab = { currentTab = it },
                uiState = uiState,
                viewModel = viewModel,
                container = container,
                useNavigationRail = widthSizeClass != WindowWidthSizeClass.Compact,
                onToggleConnection = onToggleConnection,
                onEnableMeshAndConnect = onEnableMeshAndConnect,
                onRetryVpnPermission = onRetryVpnPermission,
                onUpdateAppLanguage = onUpdateAppLanguage,
            )
        }

        uiState.pendingUriImport?.let { pending ->
            UriImportConfirmDialog(
                pending = pending,
                onDismiss = viewModel.nodeActions::dismissPendingUriImport,
                onConfirm = viewModel.nodeActions::confirmPendingUriImport,
            )
        }

        uiState.pendingForceSwitch?.let { pending ->
            ForceSwitchConfirmDialog(
                pending = pending,
                onDismiss = viewModel.nodeActions::dismissPendingForceSwitch,
                onConfirm = viewModel.nodeActions::confirmPendingForceSwitch,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MainAppShell(
    currentTab: TopLevelTab,
    onSelectTab: (TopLevelTab) -> Unit,
    uiState: MainUiState,
    viewModel: MainViewModel,
    container: AppContainer,
    useNavigationRail: Boolean,
    onToggleConnection: () -> Unit,
    onEnableMeshAndConnect: () -> Unit,
    onRetryVpnPermission: () -> Unit,
    onUpdateAppLanguage: (String) -> Unit,
) {
    var settingsSubPage by rememberSaveable { mutableStateOf(SettingsDestination.ROOT) }
    val snackbarHostState = remember { SnackbarHostState() }

    LaunchedEffect(uiState.snackbarMessage) {
        val message = uiState.snackbarMessage ?: return@LaunchedEffect
        snackbarHostState.showSnackbar(message)
        viewModel.consumeSnackbar()
    }

    val showingSettingsDetail =
        currentTab == TopLevelTab.SETTINGS && settingsSubPage != SettingsDestination.ROOT
    BackHandler(enabled = showingSettingsDetail) { settingsSubPage = SettingsDestination.ROOT }

    if (showingSettingsDetail) {
        SettingsDetailHost(
            destination = settingsSubPage,
            uiState = uiState,
            viewModel = viewModel,
            container = container,
            onBack = { settingsSubPage = SettingsDestination.ROOT },
        )
        return
    }

    Scaffold(
        topBar = { TopAppBar(title = { Text(stringResource(currentTab.labelRes)) }) },
        snackbarHost = { SnackbarHost(hostState = snackbarHostState) },
        bottomBar = {
            if (!useNavigationRail) {
                TsubasaBottomBar(currentTab = currentTab, onSelectTab = onSelectTab)
            }
        },
    ) { innerPadding ->
        MainShellBody(
            currentTab = currentTab,
            useNavigationRail = useNavigationRail,
            onSelectTab = onSelectTab,
            modifier = Modifier.fillMaxSize().padding(innerPadding),
        ) { contentModifier ->
            TopLevelTabContent(
                currentTab = currentTab,
                uiState = uiState,
                viewModel = viewModel,
                onSelectTab = onSelectTab,
                onNavigateSettingsSub = { settingsSubPage = it },
                onToggleConnection = onToggleConnection,
                onEnableMeshAndConnect = onEnableMeshAndConnect,
                onRetryVpnPermission = onRetryVpnPermission,
                onUpdateAppLanguage = onUpdateAppLanguage,
                modifier = contentModifier,
            )
        }
    }
}

@Composable
private fun TsubasaBottomBar(
    currentTab: TopLevelTab,
    onSelectTab: (TopLevelTab) -> Unit,
) {
    NavigationBar {
        TopLevelTab.entries.forEach { tab ->
            val label = stringResource(tab.labelRes)
            NavigationBarItem(
                selected = currentTab == tab,
                onClick = { onSelectTab(tab) },
                icon = { Icon(tab.icon, contentDescription = label) },
                label = { Text(label) },
            )
        }
    }
}

@Composable
private fun MainShellBody(
    currentTab: TopLevelTab,
    useNavigationRail: Boolean,
    onSelectTab: (TopLevelTab) -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable (Modifier) -> Unit,
) {
    if (useNavigationRail) {
        Row(modifier = modifier) {
            NavigationRail {
                TopLevelTab.entries.forEach { tab ->
                    val label = stringResource(tab.labelRes)
                    NavigationRailItem(
                        selected = currentTab == tab,
                        onClick = { onSelectTab(tab) },
                        icon = { Icon(tab.icon, contentDescription = label) },
                        label = { Text(label) },
                    )
                }
            }
            Box(modifier = Modifier.weight(1f).fillMaxSize()) {
                content(Modifier.fillMaxSize())
            }
        }
    } else {
        Box(modifier = modifier) {
            content(Modifier.fillMaxSize())
        }
    }
}

@Composable
private fun TopLevelTabContent(
    currentTab: TopLevelTab,
    uiState: MainUiState,
    viewModel: MainViewModel,
    onSelectTab: (TopLevelTab) -> Unit,
    onNavigateSettingsSub: (SettingsDestination) -> Unit,
    onToggleConnection: () -> Unit,
    onEnableMeshAndConnect: () -> Unit,
    onRetryVpnPermission: () -> Unit,
    onUpdateAppLanguage: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    when (currentTab) {
        TopLevelTab.HOME ->
            HomeScreen(
                uiState = uiState,
                onToggleConnection = onToggleConnection,
                onSelectMode = viewModel::setOutboundMode,
                onQuickSelectDefaultOutbound = { outbound ->
                    viewModel.nodeActions.selectGroupMember(TsubasaConstants.GROUP_DEFAULT, outbound)
                },
                onNavigateToNodes = { onSelectTab(TopLevelTab.NODES) },
                onRetryVpnPermission = onRetryVpnPermission,
                onDismissPermissionBanner = viewModel::dismissVpnPermissionBanner,
                onDismissRecoveryBanner = viewModel::dismissRecoveryBanner,
                modifier = modifier,
            )

        TopLevelTab.NODES ->
            NodesScreen(
                uiState = uiState,
                actions = viewModel.nodeActions,
                onShowMessage = viewModel::showMessage,
                modifier = modifier,
            )

        TopLevelTab.MACHINES ->
            MachinesScreen(
                uiState = uiState,
                actions = viewModel.meshActions,
                onEnableMeshAndConnect = onEnableMeshAndConnect,
                onVisibilityChanged = viewModel::setMachinesTabVisible,
                onShowMessage = viewModel::showMessage,
                modifier = modifier,
            )

        TopLevelTab.OBSERVABILITY ->
            ObservabilityScreen(
                uiState = uiState,
                actions = viewModel.opsActions,
                onLogsVisibilityChanged = viewModel::setLogsTabVisible,
                onShowMessage = viewModel::showMessage,
                modifier = modifier,
            )

        TopLevelTab.SETTINGS ->
            SettingsScreen(
                uiState = uiState,
                onUpdateTheme = viewModel::updateTheme,
                onUpdateAppLanguage = onUpdateAppLanguage,
                onCheckForUpdates = viewModel.updateActions::checkForUpdates,
                onDownloadUpdate = viewModel.updateActions::downloadUpdate,
                onShowMessage = viewModel::showMessage,
                onNavigateSub = onNavigateSettingsSub,
                modifier = modifier,
            )
    }
}

@Composable
private fun SettingsDetailHost(
    destination: SettingsDestination,
    uiState: MainUiState,
    viewModel: MainViewModel,
    container: AppContainer,
    onBack: () -> Unit,
) {
    when (destination) {
        SettingsDestination.PER_APP_PROXY ->
            PerAppProxyScreen(
                uiState = uiState,
                appRepository = container.installedAppRepository,
                onLoadApps = viewModel.opsActions::loadInstalledApps,
                onSetMode = viewModel.opsActions::setPerAppMode,
                onTogglePackage = viewModel.opsActions::togglePerAppPackage,
                onBack = onBack,
            )

        SettingsDestination.RULES_AND_RULESETS ->
            RulesAndRuleSetsScreen(
                uiState = uiState,
                actions = viewModel.opsActions,
                onBack = onBack,
            )

        SettingsDestination.NETWORK_DNS_PROTOCOL ->
            NetworkDnsProtocolScreen(
                config = uiState.config,
                onSave = viewModel.opsActions::updateNetworkDnsAndProtocol,
                onBack = onBack,
            )

        SettingsDestination.BACKUP_MIGRATION ->
            BackupMigrationScreen(
                uiState = uiState,
                actions = viewModel.opsActions,
                onShowMessage = viewModel::showMessage,
                onBack = onBack,
            )

        SettingsDestination.KEEP_ALIVE_MAINTENANCE ->
            KeepAliveAndMaintenanceScreen(
                actions = viewModel.opsActions,
                onShowMessage = viewModel::showMessage,
                onBack = onBack,
            )

        SettingsDestination.ROOT -> Unit
    }
}

@Composable
private fun UriImportConfirmDialog(
    pending: PendingUriImport,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    val parsed = pending.parsedNode
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.uri_import_title)) },
        text = {
            if (parsed != null) {
                val lookSummary = formatNodeLookSummary(look = parsed.look, sni = parsed.sni)
                val lookLine =
                    if (lookSummary != null) {
                        stringResource(R.string.uri_import_look_line, lookSummary)
                    } else {
                        ""
                    }
                Text(
                    text =
                        stringResource(
                            R.string.uri_import_detail,
                            parsed.name,
                            parsed.server,
                            parsed.transport,
                            lookLine,
                        ),
                    style = MaterialTheme.typography.bodyMedium,
                )
            } else {
                Text(
                    text =
                        stringResource(
                            R.string.uri_import_parse_error,
                            pending.parseError ?: stringResource(R.string.uri_import_invalid_format),
                        ),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.error,
                )
            }
        },
        confirmButton = {
            if (parsed != null) {
                TextButton(onClick = onConfirm) {
                    Text(stringResource(R.string.uri_import_confirm))
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(if (parsed != null) R.string.action_cancel else R.string.action_close))
            }
        },
    )
}

@Composable
private fun ForceSwitchConfirmDialog(
    pending: PendingForceSwitch,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    val detailText =
        buildString {
            append("目标节点暂不可达，已保持当前连接。")
            if (pending.previousTarget.isNotBlank()) {
                append("\n\n当前保持：${pending.previousTarget}")
            }
            append("\n目标节点：${pending.target}")
            if (pending.reason.isNotBlank()) {
                append("\n检测结果：${pending.reason}")
            }
            append("\n\n是否仍要强制切换？强制切换可能导致当前流量短暂中断。")
        }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("目标节点暂不可达") },
        text = {
            Text(
                text = detailText,
                style = MaterialTheme.typography.bodyMedium,
            )
        },
        confirmButton = {
            TextButton(onClick = onConfirm) {
                Text(
                    text = "强制切换",
                    color = MaterialTheme.colorScheme.error,
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("保持当前连接")
            }
        },
    )
}
