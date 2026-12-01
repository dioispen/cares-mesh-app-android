package com.bitchat.android.flutter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.os.Bundle
import androidx.activity.viewModels
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.bitchat.android.adminnotice.AdminNotices
import com.bitchat.android.adminnotice.SystemAdminNoticeNotifier
import com.bitchat.android.adminnotice.recordFirstRead
import com.bitchat.android.experiment.ExperimentTools
import com.bitchat.android.identity.AdminNoticeRecipientKeyStore
import com.bitchat.android.mesh.BluetoothMeshService
import com.bitchat.android.mesh.MeshService
import com.bitchat.android.service.AppShutdownCoordinator
import com.bitchat.android.service.MeshForegroundService
import com.bitchat.android.service.MeshServiceHolder
import com.bitchat.android.ui.ChatViewModel
import com.bitchat.android.util.AppConstants
import com.bitchat.android.utils.DeviceUtils
import com.bitchat.android.wifiaware.WifiAwareController
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import kotlinx.coroutines.launch

/**
 * 用來啟動 Flutter UI 的 Activity（App 進入點）。
 *
 * 以 headless 方式承載上游聊天核心 [ChatViewModel]（#49），建立方式與 `MainActivity` 相同：
 * 同一個 factory、mesh service 同樣取自 [MeshServiceHolder]。前景（resumed）時把 mesh delegate
 * 掛成 [ChatViewModel]，暫停時卸下（[ForegroundMeshDelegate]），讓背景時由 `BluetoothMeshService`
 * 自己發私訊通知、不送已讀回條——上游聊天的「App 在前景」就是這個 delegate 有沒有掛上。
 *
 * 這裡只「掛」delegate，不啟動 mesh、不要求權限：mesh 由 Flutter 呼叫 `startMesh`
 * （或 `MeshForegroundService`）啟動，權限由 Flutter 的 setup 流程經 `requestPermissions` 要求。
 * mesh 尚未啟動時掛上 delegate 只是不會收到回呼，沒有副作用。
 *
 * 通知點擊（#57）：上游的聊天通知點下去都開這個 Activity（manifest `singleTop`、通知 intent 帶
 * `SINGLE_TOP | CLEAR_TOP`）。App 還在時由 [onNewIntent] 收到，App 已關閉（只剩前景服務）時由
 * [onCreate] 冷啟動收到。兩者都照 `MainActivity.handleNotificationIntent` 讀 intent extras
 * （[AppNavigation.fromNotification]）並清掉該對話的通知，但不直接開畫面：只有 Dart 知道何時可以
 * 導航（走完自己的 setup 與登入之後），所以把目的地交給 [PendingAppNavigation]，由 Dart 以
 * `chat_takePendingNavigation` 取走。
 */
class FlutterChatActivity : FlutterFragmentActivity() {

    // Same source as MainActivity: the process-wide holder shared with MeshForegroundService.
    private lateinit var meshService: BluetoothMeshService
    private lateinit var unifiedMeshService: MeshService

    private val chatViewModel: ChatViewModel by viewModels {
        object : ViewModelProvider.Factory {
            override fun <T : ViewModel> create(modelClass: Class<T>): T {
                @Suppress("UNCHECKED_CAST")
                return ChatViewModel(application, meshService, unifiedMeshService) as T
            }
        }
    }

    /** The notification tap Dart has yet to act on; kept across Activity recreation. */
    private val pendingNavigation: PendingAppNavigation by viewModels()

    /** 大頭貼選圖；registerForActivityResult 必須在 STARTED 之前，所以在欄位初始化時建立。 */
    private val avatarPhotoPicker = AvatarPhotoPicker(this)

    private var channels: BitchatFlutterChannels? = null
    private var chatBridge: ChatBridge? = null
    private var settingsBridge: SettingsBridge? = null
    private var adminNoticeBridge: AdminNoticeBridge? = null

    /**
     * The ongoing notification's quit action: AppShutdownCoordinator broadcasts this before it
     * kills the process, as MainActivity listens for it. Without it the UI stayed on screen until
     * the kill up to 5 s later and looked like a crash.
     */
    private val forceFinishReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AppConstants.UI.ACTION_FORCE_FINISH) finishAffinity()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Opened again within the notification quit's shutdown: call it off before anything else,
        // or the process is killed under the starting UI. Before getOrCreate, so a mesh the
        // shutdown already stopped is replaced with a fresh one.
        val resumedFromShutdown = AppShutdownCoordinator.cancelPendingShutdown()

        // Resolve the mesh instances before super.onCreate(): when the Activity is recreated,
        // FragmentActivity restores the FlutterFragment inside super.onCreate(), and that calls
        // configureFlutterEngine(), which needs chatViewModel. getOrCreate only constructs the
        // services; it never starts the mesh.
        meshService = MeshServiceHolder.getOrCreate(applicationContext)
        unifiedMeshService = MeshServiceHolder.getUnifiedOrCreate(applicationContext)
        super.onCreate(savedInstanceState)

        ContextCompat.registerReceiver(
            this,
            forceFinishReceiver,
            IntentFilter(AppConstants.UI.ACTION_FORCE_FINISH),
            AppConstants.UI.PERMISSION_FORCE_FINISH,
            null,
            ContextCompat.RECEIVER_NOT_EXPORTED
        )

        // Phones stay portrait, tablets rotate — what OrientationAwareActivity does, which this
        // FlutterFragmentActivity can't extend. With configChanges in the manifest a rotation
        // re-lays out Flutter instead of recreating the Activity (#78).
        requestedOrientation = if (DeviceUtils.isTablet(this)) {
            ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        } else {
            ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
        }

        // Foreground: the ChatViewModel is the mesh delegate while resumed (mirrors MainActivity's
        // onResume/onPause); paused, the foreground service owns DM notifications.
        val foreground = ForegroundMeshDelegate(unifiedMeshService) { chatViewModel }
        lifecycle.addObserver(foreground)

        // Keep the unified mesh delegate attached when Wi-Fi Aware starts after the UI.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                WifiAwareController.running.collect { running ->
                    if (running) foreground.reattach()
                }
            }
        }

        // A notification tap that started the Activity (cold start). Not when it is recreated:
        // its intent is the one it was first started with, and that tap is already pending.
        if (savedInstanceState == null) receiveNotificationTap(intent)

        if (resumedFromShutdown) restartMeshAfterCancelledShutdown()
    }

    /**
     * The cancelled shutdown had already stopped the mesh and the foreground service's
     * notification; ACTION_START brings both back. Dart's startMesh would too, but only after
     * setup and sign-in.
     */
    private fun restartMeshAfterCancelledShutdown() {
        try { MeshForegroundService.start(applicationContext) } catch (_: Exception) { }
    }

    override fun onDestroy() {
        try { unregisterReceiver(forceFinishReceiver) } catch (_: IllegalArgumentException) { }
        super.onDestroy()
    }

    /** A notification tapped while the Activity exists (singleTop / CLEAR_TOP bring it back). */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (AppShutdownCoordinator.cancelPendingShutdown()) restartMeshAfterCancelledShutdown()
        receiveNotificationTap(intent)
    }

    /**
     * What `MainActivity.handleNotificationIntent` does, minus opening the screen: clear that
     * chat's notifications, then leave the destination for Dart. Any other intent (launcher, the
     * mesh service's notification) only brings the app to the front.
     */
    private fun receiveNotificationTap(intent: Intent) {
        val navigation = AppNavigation.fromNotification(intent) ?: return
        navigation.clearNotifications(chatViewModel)
        pendingNavigation.offer(navigation)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // One emitter per engine, shared by the bridges; BitchatFlutterChannels registers the
        // only method/stream handlers and hands chat, settings and Admin Notice methods on to
        // ChatBridge, SettingsBridge and AdminNoticeBridge.
        val events = BridgeEventEmitter()
        val chat = ChatBridge(chatViewModel, events, pendingNavigation = pendingNavigation)
        chatBridge = chat
        val settings = SettingsBridge(
            device = AndroidSettingsDevice(this, activity = this),
            meshSettings = UpstreamMeshBackgroundSettings(applicationContext),
            panicClear = chatViewModel::panicClearAllData
        )
        settingsBridge = settings
        // Both stores are process-wide: the mesh service decrypts with the same recipient key, and
        // the Inbox's presenter writes the notices this engine lists. The first reading of a
        // targeted notice writes its readAt receipt (#143). Sign-out's clearKey takes back the
        // notifications of the targeted notices it deletes.
        val adminNotice = AdminNoticeBridge(
            keyStore = { AdminNoticeRecipientKeyStore.getInstance(applicationContext) },
            notices = AdminNotices.store(applicationContext),
            notifier = SystemAdminNoticeNotifier(applicationContext),
            events = events,
            onFirstRead = AdminNotices.receipts::recordFirstRead
        )
        adminNoticeBridge = adminNotice
        // 傳遞 activity (this) 給 channels，以便支援權限請求
        channels = BitchatFlutterChannels(
            context = this,
            messenger = flutterEngine.dartExecutor.binaryMessenger,
            activity = this,
            events = events,
            // ExperimentTools: debug-only field-experiment methods (#70); none in release.
            additionalMethodHandlers = listOf(chat, settings, adminNotice) + ExperimentTools.bridgeHandlers(),
            avatarPhotoPicker = avatarPhotoPicker
        )
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channels?.destroy()
        channels = null
        chatBridge?.destroy()
        chatBridge = null
        settingsBridge?.destroy()
        settingsBridge = null
        adminNoticeBridge?.destroy()
        adminNoticeBridge = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
