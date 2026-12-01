package com.bitchat.android.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import com.bitchat.android.experiment.ExperimentTools
import com.bitchat.android.flutter.FlutterChatActivity
import com.bitchat.android.gateway.AdminNoticeListenerRuntime
import com.bitchat.android.gateway.MeshGatewayRuntime
import com.bitchat.android.R
import com.bitchat.android.mesh.BluetoothMeshService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

class MeshForegroundService : Service() {

    companion object {
        private const val CHANNEL_ID = "bitchat_mesh_service"
        private const val NOTIFICATION_ID = 10001

        const val ACTION_START = "com.bitchat.android.service.START"
        const val ACTION_STOP = "com.bitchat.android.service.STOP"
        const val ACTION_QUIT = "com.bitchat.android.service.QUIT"
        const val ACTION_UPDATE_NOTIFICATION = "com.bitchat.android.service.UPDATE_NOTIFICATION"
        /** The ongoing notification's delete intent: the user swiped it away (#80). */
        const val ACTION_NOTIFICATION_DISMISSED = "com.bitchat.android.service.NOTIFICATION_DISMISSED"
        /** Rebuild and post the ongoing notification, e.g. after auto-restore was switched (#80). */
        const val ACTION_REPOST_NOTIFICATION = "com.bitchat.android.service.REPOST_NOTIFICATION"

        fun start(context: Context) {
            val intent = Intent(context, MeshForegroundService::class.java).apply { action = ACTION_START }

            // Only launch as an FGS when onStartCommand can promote immediately.
            val shouldStartForeground = shouldStartAsForeground(context)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (shouldStartForeground) {
                    context.startForegroundService(intent)
                } else {
                    android.util.Log.i(
                        "MeshForegroundService",
                        "Not starting service on API>=26 (shouldStartForeground=$shouldStartForeground)"
                    )
                }
            } else {
                if (MeshServicePreferences.isBackgroundEnabled(true)) {
                    context.startService(intent)
                } else {
                    android.util.Log.i("MeshForegroundService", "Background disabled; not starting service (pre-O)")
                }
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, MeshForegroundService::class.java).apply { action = ACTION_STOP }
            context.startService(intent)
        }

        /**
         * Posts the ongoing notification again so a changed auto-restore setting applies at once.
         * Only call it while background is enabled, when the service is already running.
         */
        fun repostNotification(context: Context) {
            val intent = Intent(context, MeshForegroundService::class.java).apply { action = ACTION_REPOST_NOTIFICATION }
            context.startService(intent)
        }

        private val foregroundActive = MutableStateFlow(false)

        /** Whether the service runs in the foreground, so the mesh survives the app leaving the screen (P1-6). */
        val isForegroundActive: StateFlow<Boolean> = foregroundActive.asStateFlow()

        /** Whether background operation is active, and if not, why. */
        fun backgroundStatus(context: Context): MeshBackgroundStatus = MeshBackgroundStatus.resolve(
            serviceInForeground = foregroundActive.value,
            backgroundEnabled = MeshServicePreferences.isBackgroundEnabled(true),
            hasBluetoothPermissions = hasBluetoothPermissionsStatic(context)
        )

        private fun shouldStartAsForeground(context: Context): Boolean {
            return MeshServicePreferences.isBackgroundEnabled(true) &&
                    hasBluetoothPermissionsStatic(context)
        }

        private fun hasBluetoothPermissionsStatic(ctx: Context): Boolean {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                androidx.core.content.ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.BLUETOOTH_ADVERTISE) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                androidx.core.content.ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.BLUETOOTH_CONNECT) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                androidx.core.content.ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.BLUETOOTH_SCAN) == android.content.pm.PackageManager.PERMISSION_GRANTED
            } else {
                val fine = androidx.core.content.ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.ACCESS_FINE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
                val coarse = androidx.core.content.ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.ACCESS_COARSE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
                fine || coarse
            }
        }

    }

    private lateinit var notificationManager: NotificationManagerCompat
    private lateinit var peerAvailabilityNotifier: PeerAvailabilityNotifier
    private var updateJob: Job? = null
    private val meshService: BluetoothMeshService?
        get() = MeshServiceHolder.meshService
    private val unifiedMeshService: com.bitchat.android.mesh.MeshService?
        get() = MeshServiceHolder.unifiedMeshService
    private val serviceJob = Job()
    // Service lifecycle callbacks and notification state are main-thread confined.
    private val scope = CoroutineScope(Dispatchers.Main.immediate + serviceJob)
    private var isInForeground: Boolean = false
        set(value) {
            field = value
            foregroundActive.value = value
        }
    private var isShuttingDown: Boolean = false
    private var lastNotifiedPeerCount: Int? = null
    private var gateway: MeshGatewayRuntime? = null
    private var adminNoticeListener: AdminNoticeListenerRuntime? = null
    private var standingReportResender: Job? = null

    /**
     * Posts the ongoing notification again whenever the app comes to the front (#84): a notification
     * the user swiped away on Android 14+ comes back then, with the current peer count. It never
     * touches [PeerAvailabilityNotifier]. Observed for the service's lifetime.
     */
    private val appForegroundObserver = object : DefaultLifecycleObserver {
        override fun onStart(owner: LifecycleOwner) {
            repostNotificationIfNeeded(RepostTrigger.APP_STARTED)
        }
    }

    override fun onCreate() {
        super.onCreate()
        notificationManager = NotificationManagerCompat.from(this)
        peerAvailabilityNotifier = PeerAvailabilityNotifier(
            context = applicationContext,
            scope = scope,
            isAppCurrentlyInBackground = {
                !ProcessLifecycleOwner.get()
                    .lifecycle
                    .currentState
                    .isAtLeast(Lifecycle.State.STARTED)
            }
        )
        createChannel()
        // Added while the app is already in front, this calls onStart at once; before the service
        // is promoted that reposts nothing.
        ProcessLifecycleOwner.get().lifecycle.addObserver(appForegroundObserver)

        // Ensure mesh service exists in holder (create if needed)
        val existing = MeshServiceHolder.meshService
        if (existing != null) {
            Log.d("MeshForegroundService", "Using existing BluetoothMeshService from holder")
        } else {
            val created = MeshServiceHolder.getOrCreate(applicationContext)
            Log.i("MeshForegroundService", "Created new BluetoothMeshService via holder")
            MeshServiceHolder.attach(created)
        }
        MeshServiceHolder.getUnifiedOrCreate(applicationContext)

        // The debug-only experiment sender (#70) runs in this service's scope so it keeps
        // sending while the app is in the background.
        ExperimentTools.onMeshServiceCreated(scope)

        // The Gateway (#111) writes verified Health Reports to Firestore for as long as the mesh
        // service runs, so it keeps working with the App's screens closed.
        gateway = MeshGatewayRuntime.start(applicationContext)
        // The Gateway's inbound direction (#136): Admin Notices from Firestore reach the Inbox, and
        // are notified, while the App's screens are closed.
        adminNoticeListener = AdminNoticeListenerRuntime.start()

        // A raised SOS or an injury report is sent again every 30 min while it stands, so it
        // does not expire from the mesh after 2 h, screens closed or not (ADR-0012).
        standingReportResender = StandingReportRebroadcaster.start(scope)

        // Notification content is driven by peer-state changes, not a permanent timer.
        updateJob = scope.launch {
            com.bitchat.android.services.AppStateStore.peers
                .map { peers -> peers.distinct().size }
                .distinctUntilChanged()
                .collect { peerCount ->
                    peerAvailabilityNotifier.onPeerCountChanged(
                        peerCount = peerCount,
                        isAppInBackground = !ProcessLifecycleOwner.get()
                            .lifecycle
                            .currentState
                            .isAtLeast(Lifecycle.State.STARTED)
                    )
                    if (isInForeground) updateNotification(force = false)
                }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (isShuttingDown && intent?.action == ACTION_START) {
            AppShutdownCoordinator.cancelPendingShutdown()
            isShuttingDown = false
        }
        // The app was opened again and called the shutdown off (FlutterChatActivity): serve this
        // intent normally instead of ignoring every one until a kill that will never come.
        if (isShuttingDown && intent?.action != ACTION_QUIT && !AppShutdownCoordinator.isShutdownPending) {
            isShuttingDown = false
        }
        if (isShuttingDown && intent?.action != ACTION_QUIT) {
            return START_NOT_STICKY
        }
        when (intent?.action) {
            ACTION_STOP -> {
                // Stop FGS and mesh cleanly
                updateJob?.cancel()
                updateJob = null
                try { com.bitchat.android.services.MessageRouter.tryGetInstance()?.stopOutboxScheduler() } catch (_: Exception) { }
                try { unifiedMeshService?.stopServices() ?: meshService?.stopServices() } catch (_: Exception) { }
                try { MeshServiceHolder.clear() } catch (_: Exception) { }
                try { stopForeground(true) } catch (_: Exception) { }
                clearMeshNotifications()
                isInForeground = false
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_QUIT -> {
                isShuttingDown = true
                updateJob?.cancel()
                updateJob = null
                try { stopForeground(true) } catch (_: Exception) { }
                clearMeshNotifications()
                isInForeground = false
                // Fully stop all background activity, stop Tor (without changing setting), then kill the app
                AppShutdownCoordinator.requestFullShutdownAndKill(
                    app = application,
                    mesh = unifiedMeshService,
                    notificationManager = notificationManager,
                    stopForeground = {
                        try { stopForeground(true) } catch (_: Exception) { }
                        isInForeground = false
                    },
                    stopService = { stopSelf() }
                )
                return START_NOT_STICKY
            }
            ACTION_NOTIFICATION_DISMISSED -> {
                repostNotificationIfNeeded(RepostTrigger.DISMISSED)
                return START_STICKY
            }
            ACTION_REPOST_NOTIFICATION -> {
                repostNotificationIfNeeded(RepostTrigger.SETTING_CHANGED)
                return START_STICKY
            }
            ACTION_UPDATE_NOTIFICATION -> {
                // If we became eligible and are not in foreground yet, promote once
                if (MeshServicePreferences.isBackgroundEnabled(true) && hasAllRequiredPermissions() && !isInForeground) {
                    val count = getUnifiedActivePeerCount()
                    val n = buildNotification(count)
                    startForegroundCompat(n)
                    isInForeground = true
                    lastNotifiedPeerCount = count
                } else {
                    updateNotification(force = true)
                }
            }
            else -> { /* ACTION_START or null */ }
        }

        // Ensure mesh is running (only after permissions are granted)
        ensureMeshStarted()

        // Promote exactly once when eligible, otherwise stay background (or stop).
        // POST_NOTIFICATIONS is intentionally not an eligibility requirement: Android 13+
        // still allows foreground services and exposes them in the system task manager.
        if (MeshServicePreferences.isBackgroundEnabled(true) && hasAllRequiredPermissions() && !isInForeground) {
            val count = getUnifiedActivePeerCount()
            val notification = buildNotification(count)
            startForegroundCompat(notification)
            isInForeground = true
            lastNotifiedPeerCount = count
        }

        return START_STICKY
    }

    private fun ensureMeshStarted() {
        if (isShuttingDown) return
        try {
            com.bitchat.android.wifiaware.WifiAwareController.startIfPossible()
        } catch (e: Exception) {
            android.util.Log.e("MeshForegroundService", "Failed to ensure Wi-Fi Aware transport: ${e.message}")
        }

        try {
            android.util.Log.d("MeshForegroundService", "Ensuring mesh service is started")
            val service = MeshServiceHolder.getUnifiedOrCreate(applicationContext)
            service.startServices()
        } catch (e: Exception) {
            android.util.Log.e("MeshForegroundService", "Failed to start mesh service: ${e.message}")
        }
    }

    private fun updateNotification(force: Boolean) {
        if (isShuttingDown) {
            clearMeshNotifications()
            return
        }
        val count = getUnifiedActivePeerCount()
        if (MeshServicePreferences.isBackgroundEnabled(true) && hasAllRequiredPermissions()) {
            if (lastNotifiedPeerCount != count) {
                startForegroundCompat(buildNotification(count))
                lastNotifiedPeerCount = count
            }
        } else if (force) {
            // If disabled and forced, make sure to remove any prior foreground state
            try { stopForeground(false) } catch (_: Exception) { }
            clearMeshNotifications()
            isInForeground = false
            lastNotifiedPeerCount = null
        }
    }

    /** Posts the ongoing notification again under the same ID; it stays silent (low importance, alert once). */
    private fun repostNotificationIfNeeded(trigger: RepostTrigger) {
        val state = MeshNotificationState(
            inForeground = isInForeground,
            backgroundEnabled = MeshServicePreferences.isBackgroundEnabled(true),
            hasPermissions = hasAllRequiredPermissions(),
            shuttingDown = isShuttingDown,
            autoRestore = MeshServicePreferences.isNotificationAutoRestoreEnabled(),
            userCanDismiss = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        )
        if (!shouldRepostMeshNotification(trigger, state)) return
        val count = getUnifiedActivePeerCount()
        startForegroundCompat(buildNotification(count))
        lastNotifiedPeerCount = count
    }

    private fun clearMeshNotifications() {
        notificationManager.cancel(NOTIFICATION_ID)
        peerAvailabilityNotifier.clear()
    }

    private fun hasAllRequiredPermissions(): Boolean {
        // For starting FGS with connectedDevice|dataSync, we need:
        // - Foreground service permissions (declared in manifest)
        // - One of the device-related permissions (we request BL perms at runtime)
        // POST_NOTIFICATIONS controls notification-drawer visibility, not FGS eligibility.
        return hasBluetoothPermissions()
    }

    private fun getUnifiedActivePeerCount(): Int {
        return try {
            unifiedMeshService?.getActivePeerCount() ?: meshService?.getActivePeerCount() ?: 0
        } catch (_: Exception) {
            0
        }
    }

    private fun hasBluetoothPermissions(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.BLUETOOTH_ADVERTISE) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
            androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.BLUETOOTH_CONNECT) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
            androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.BLUETOOTH_SCAN) == android.content.pm.PackageManager.PERMISSION_GRANTED
        } else {
            // Prior to S, scanning requires location permissions
            val fine = androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.ACCESS_FINE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
            val coarse = androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.ACCESS_COARSE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
            fine || coarse
        }
    }

    private fun buildNotification(activePeers: Int): Notification {
        val openIntent = Intent(this, FlutterChatActivity::class.java)
        val pendingIntent = PendingIntent.getActivity(
            this, 0, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0)
        )

        // Action: Quit Bitchat
        val quitIntent = Intent(this, MeshForegroundService::class.java).apply { action = ACTION_QUIT }
        val quitPendingIntent = PendingIntent.getService(
            this, 1, quitIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0)
        )

        val title = getString(R.string.app_name)
        val content = getString(R.string.mesh_service_notification_content, activePeers)

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(content)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(pendingIntent)
            // Add an action button that appears when notification is expanded
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                getString(R.string.notification_action_quit_bitchat),
                quitPendingIntent
            )

        // Auto-restore (#80): learn that the user swiped the notification away, to post it again.
        if (MeshServicePreferences.isNotificationAutoRestoreEnabled()) {
            val dismissedIntent = Intent(this, MeshForegroundService::class.java).apply { action = ACTION_NOTIFICATION_DISMISSED }
            builder.setDeleteIntent(
                PendingIntent.getService(
                    this, 2, dismissedIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0)
                )
            )
        }
        return builder.build()
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                getString(R.string.mesh_service_channel_name),
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = getString(R.string.mesh_service_channel_desc)
                setShowBadge(false)
            }
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .createNotificationChannel(channel)
        }
    }

    private fun hasLocationPermission(): Boolean {
        val fine = androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.ACCESS_FINE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
        val coarse = androidx.core.content.ContextCompat.checkSelfPermission(this, android.Manifest.permission.ACCESS_COARSE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
        return fine || coarse
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 34) {
            val type = if (hasLocationPermission()) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
            } else {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            }
            try {
                startForeground(NOTIFICATION_ID, notification, type)
            } catch (e: SecurityException) {
                // Fallback for cases where "While In Use" permission exists but background start is restricted
                if (type and ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION != 0) {
                     android.util.Log.w("MeshForegroundService", "Failed to start with LOCATION type, falling back to CONNECTED_DEVICE: ${e.message}")
                     startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                } else {
                    throw e
                }
            }
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        ProcessLifecycleOwner.get().lifecycle.removeObserver(appForegroundObserver)
        updateJob?.cancel()
        updateJob = null
        ExperimentTools.onMeshServiceDestroyed()
        gateway?.stop()
        gateway = null
        adminNoticeListener?.stop()
        adminNoticeListener = null
        standingReportResender?.cancel()
        standingReportResender = null
        // Cancel the service coroutine scope to prevent leaks
        try { serviceJob.cancel() } catch (_: Exception) { }
        // Best-effort ensure we are not marked foreground
        if (isInForeground) {
            try { stopForeground(true) } catch (_: Exception) { }
            isInForeground = false
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
