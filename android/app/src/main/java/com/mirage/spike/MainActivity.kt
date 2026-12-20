package com.mirage.spike

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.mirage.spike.audit.AuditTrail
import com.mirage.spike.audit.AuditAction
import com.mirage.spike.audit.AuditOutcome
import com.mirage.spike.audit.AuditDetails
import com.mirage.spike.audit.AuditSource
import com.mirage.spike.audit.AuditControl

class MainActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AuditTrail.initialize(applicationContext)
        AuditTrail.record(AuditAction.APP_SESSION, AuditOutcome.SUCCEEDED,
            details = AuditDetails(source = AuditSource.TOUCH, control = AuditControl.OPEN))
        enableEdgeToEdge()
        dispatchCommand(intent)
        setContent {
            MirageTheme {
                Surface(Modifier.fillMaxSize()) {
                    AppRoot(
                        onStartService = ::startMockService,
                        onStopService = ::stopMockService,
                        onOpenDevSettings = ::openDeveloperSettings,
                        onRequestBattery = ::requestIgnoreBatteryOptimizations,
                        setupChecks = ::setupChecks,
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        dispatchCommand(intent)
    }

    /** `adb shell am start -n com.mirage.app/.MainActivity --es cmd <command> --es token <token> [--es key value ...]` */
    private fun dispatchCommand(intent: Intent?) {
        val cmd = intent?.getStringExtra("cmd") ?: return
        val args = mutableMapOf("cmd" to cmd)
        intent.extras?.keySet()?.forEach { k -> intent.extras?.get(k)?.let { args[k] = it.toString() } }
        CommandBus.commands.tryEmit(args)
        intent.removeExtra("cmd")
    }

    private fun startMockService() {
        val intent = Intent(this, MockLocationService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
    }

    private fun stopMockService() {
        startService(Intent(this, MockLocationService::class.java).setAction(MockLocationService.ACTION_STOP))
    }

    private fun openDeveloperSettings() {
        runCatching { startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }
    }

    @Suppress("BatteryLife")
    private fun requestIgnoreBatteryOptimizations() {
        runCatching {
            startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
            )
        }
    }

    /** Live state of the one-time setup, so the Setup dialog can show ✓ / ✗ per step. */
    private fun setupChecks(): SetupChecks = SetupChecks(
        location = ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED,
        notifications = NotificationManagerCompat.from(this).areNotificationsEnabled(),
        battery = (getSystemService(POWER_SERVICE) as PowerManager).isIgnoringBatteryOptimizations(packageName),
    )
}

@Composable
private fun AppRoot(
    onStartService: () -> Unit,
    onStopService: () -> Unit,
    onOpenDevSettings: () -> Unit,
    onRequestBattery: () -> Unit,
    setupChecks: () -> SetupChecks,
) {
    val context = LocalContext.current
    fun fineGranted() = ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) ==
        PackageManager.PERMISSION_GRANTED
    // Permission is live state: it flips the moment the dialog is answered, and is
    // re-checked whenever the app comes back to the foreground (granted via Settings).
    var hasLocPerm by remember { mutableStateOf(fineGranted()) }
    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { hasLocPerm = fineGranted() }

    var explainLocation by rememberSaveable { mutableStateOf(!hasLocPerm) }
    if (explainLocation && !hasLocPerm) {
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { explainLocation = false },
            title = { androidx.compose.material3.Text("How Mirage uses location") },
            text = { androidx.compose.material3.Text(
                "Mirage uses precise location to show your real position, start trips and record a real journey you choose. Recording can continue when the screen is off until you stop it. " +
                "Online searches and routes may send locations and search terms to Mirage and its map services. Simulated positions can affect other apps on this phone. " +
                "You can skip this request or stop a session using its notification."
            ) },
            confirmButton = {
                androidx.compose.material3.TextButton(onClick = {
                    explainLocation = false
                    permissionLauncher.launch(neededPermissions())
                }) { androidx.compose.material3.Text("Continue") }
            },
            dismissButton = {
                androidx.compose.material3.TextButton(onClick = { explainLocation = false }) {
                    androidx.compose.material3.Text("Skip for now")
                }
            }
        )
    }
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val obs = LifecycleEventObserver { _, e -> if (e == Lifecycle.Event.ON_RESUME) hasLocPerm = fineGranted() }
        lifecycleOwner.lifecycle.addObserver(obs)
        onDispose { lifecycleOwner.lifecycle.removeObserver(obs) }
    }

    MapScreen(
        onStartService = onStartService,
        onStopService = onStopService,
        onOpenDevSettings = onOpenDevSettings,
        onRequestBattery = onRequestBattery,
        onRequestPermissions = { if (hasLocPerm) permissionLauncher.launch(neededPermissions()) else explainLocation = true },
        setupChecks = setupChecks,
        hasLocPerm = hasLocPerm,
    )
}

private fun neededPermissions(): Array<String> {
    val perms = mutableListOf(
        Manifest.permission.ACCESS_FINE_LOCATION,
        Manifest.permission.ACCESS_COARSE_LOCATION,
    )
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        perms.add(Manifest.permission.POST_NOTIFICATIONS)
    }
    return perms.toTypedArray()
}
