package com.bitchat.android.service

import android.app.Application
import android.os.Process
import androidx.core.app.NotificationManagerCompat
import com.bitchat.android.mesh.MeshService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicLong

/**
 * Coordinates a full application shutdown:
 * - Stop mesh cleanly
 * - Stop foreground service/notification
 * - Wait for pending conversation writes (at most 5 s)
 * - Clear in-memory AppState and kill the process
 *
 * Tor and Nostr are not touched: CARES runs mesh-only and never starts them (see
 * BitchatApplication). Stopping a Tor that never ran waited out its whole stop timeout, so every
 * quit took the full 5 s, during which a relaunch landed in the dying process.
 *
 * Until the kill, [cancelPendingShutdown] can call the shutdown off (the app was opened again).
 * Steps that cannot be undone in-process (PowerManager, AppState) therefore run only after the
 * wait, right before the kill; the mesh is restarted by MeshForegroundService's ACTION_START.
 */
object AppShutdownCoordinator {
    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private val shutdownToken = AtomicLong(0L)
    @Volatile
    private var shutdownJob: Job? = null

    /** Whether a requested shutdown is still on its way to killing the process. */
    val isShutdownPending: Boolean
        get() = shutdownJob?.isActive == true

    /**
     * Calls off a pending shutdown. Returns true when one was pending, so the caller knows the
     * mesh was stopped and has to be started again.
     */
    fun cancelPendingShutdown(): Boolean {
        val wasPending = isShutdownPending
        shutdownToken.incrementAndGet()
        shutdownJob?.cancel()
        shutdownJob = null
        return wasPending
    }

    fun requestFullShutdownAndKill(
        app: Application,
        mesh: MeshService?,
        notificationManager: NotificationManagerCompat,
        stopForeground: () -> Unit,
        stopService: () -> Unit
    ) {
        val token = shutdownToken.incrementAndGet()
        shutdownJob?.cancel()
        val job = scope.launch {
            // Signal UI to finish gracefully before we kill the process
            try {
                val intent = android.content.Intent(com.bitchat.android.util.AppConstants.UI.ACTION_FORCE_FINISH)
                    .setPackage(app.packageName)
                app.sendBroadcast(intent, com.bitchat.android.util.AppConstants.UI.PERMISSION_FORCE_FINISH)
            } catch (_: Exception) { }

            // Stop mesh (best-effort)
            try { mesh?.stopServices() } catch (_: Exception) { }

            // Stop foreground and clear notification
            try { stopForeground() } catch (_: Exception) { }
            try { notificationManager.cancel(10001) } catch (_: Exception) { }

            // Wait up to 5 seconds for pending conversation writes
            withTimeoutOrNull(5000) {
                try {
                    com.bitchat.android.services.AppStateStore.awaitConversationPersistence()
                } catch (_: Exception) { }
            }

            // Past this point the shutdown is committed: nothing below can be undone in-process.
            if (!isActive || shutdownToken.get() != token) return@launch
            try { com.bitchat.android.mesh.PowerManager.getInstance(app).shutdown() } catch (_: Exception) { }
            try { com.bitchat.android.services.AppStateStore.clear() } catch (_: Exception) { }

            // Stop the service itself
            if (!isActive || shutdownToken.get() != token) return@launch
            try { stopService() } catch (_: Exception) { }

            // Hard kill the app process
            if (!isActive || shutdownToken.get() != token) return@launch
            try { Process.killProcess(Process.myPid()) } catch (_: Exception) { }
            try { System.exit(0) } catch (_: Exception) { }
        }
        shutdownJob = job
        job.invokeOnCompletion {
            if (shutdownJob === job) {
                shutdownJob = null
            }
        }
    }
}
