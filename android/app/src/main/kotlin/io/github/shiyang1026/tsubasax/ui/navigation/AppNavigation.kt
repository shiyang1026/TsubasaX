package io.github.shiyang1026.tsubasax.ui.navigation

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import io.github.shiyang1026.tsubasax.AppContainer
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.home.HomeScreen
import io.github.shiyang1026.tsubasax.ui.nodes.NodesScreen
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
import io.github.shiyang1026.tsubasax.ui.viewmodel.PendingUriImport

enum class TopLevelTab(
    val label: String,
    val icon: ImageVector,
) {
    HOME("首页", Icons.Filled.Home),
    NODES("节点", Icons.Filled.Dns),
    OBSERVABILITY("观测", Icons.Filled.QueryStats),
    SETTINGS("设置", Icons.Filled.Settings),
}

@Composable
fun TsubasaXAppRoot(
    viewModel: MainViewModel,
    container: AppContainer,
    widthSizeClass: WindowWidthSizeClass,
    onToggleConnection: () -> Unit,
    onRetryVpnPermission: () -> Unit,
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val lifecycleOwner = LocalLifecycleOwner.current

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
                onRetryVpnPermission = onRetryVpnPermission,
            )
        }

        uiState.pendingUriImport?.let { pending ->
            UriImportConfirmDialog(
                pending = pending,
                onDismiss = viewModel.nodeActions::dismissPendingUriImport,
                onConfirm = viewModel.nodeActions::confirmPendingUriImport,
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
    onRetryVpnPermission: () -> Unit,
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
        topBar = { TopAppBar(title = { Text(currentTab.label) }) },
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
                onRetryVpnPermission = onRetryVpnPermission,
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
            NavigationBarItem(
                selected = currentTab == tab,
                onClick = { onSelectTab(tab) },
                icon = { Icon(tab.icon, contentDescription = tab.label) },
                label = { Text(tab.label) },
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
                    NavigationRailItem(
                        selected = currentTab == tab,
                        onClick = { onSelectTab(tab) },
                        icon = { Icon(tab.icon, contentDescription = tab.label) },
                        label = { Text(tab.label) },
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
    onRetryVpnPermission: () -> Unit,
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
        title = { Text("确认导入外部节点链接") },
        text = {
            if (parsed != null) {
                Text(
                    text = "名称：${parsed.name}\n服务器：${parsed.server}\n传输：${parsed.transport}\n\n确认将该节点导入本地配置吗？",
                    style = MaterialTheme.typography.bodyMedium,
                )
            } else {
                Text(
                    text = "无法解析该 tsubasa:// 链接：${pending.parseError ?: "格式无效"}",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.error,
                )
            }
        },
        confirmButton = {
            if (parsed != null) {
                TextButton(onClick = onConfirm) {
                    Text("确认导入")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(if (parsed != null) "取消" else "关闭")
            }
        },
    )
}
