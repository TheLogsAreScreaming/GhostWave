package org.ghostwave.ghostwave_app

import android.app.StatusBarManager
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * App-icon shortcuts and the home-screen widget. Both only open the app at a place
 * (`ghostwave://open/<action>`): nothing is sent from the home screen, and an SOS
 * still needs the hold on the SOS screen.
 */
object HomeSurfaces {
    private const val LAUNCH_CHANNEL = "org.ghostwave/launch"
    private const val WIDGET_CHANNEL = "org.ghostwave/home_widget"
    private const val PREFS = "ghostwave_widget"

    /** The only places a shortcut or the widget may open. */
    val ACTIONS = setOf("sos", "checkin", "chats")

    private var launch: MethodChannel? = null

    @Volatile
    private var pending: String? = null

    /** Wires both channels to a new engine. */
    fun attach(app: Context, messenger: BinaryMessenger) {
        launch = MethodChannel(messenger, LAUNCH_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    // read once: an action is handled exactly once
                    "takePending" -> result.success(synchronized(this) { pending.also { pending = null } })
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(messenger, WIDGET_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "update" -> {
                    app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                        .putString("status", call.argument<String>("status") ?: "")
                        .putString("detail", call.argument<String>("detail") ?: "")
                        .putBoolean("alert", call.argument<Boolean>("alert") ?: false)
                        .apply()
                    refreshWidgets(app)
                    result.success(null)
                }
                "offerSosTile" -> offerSosTile(app, result)
                else -> result.notImplemented()
            }
        }
    }

    /**
     * Asks the system to offer the SOS Quick Settings tile (Android 13+; the
     * user decides in the system's own dialog). Answers "added", "already",
     * "declined", or "manual" where the system has no such dialog.
     */
    private fun offerSosTile(app: Context, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success("manual")
            return
        }
        val bar = app.getSystemService(StatusBarManager::class.java)
        if (bar == null) {
            result.success("manual")
            return
        }
        var answered = false
        try {
            bar.requestAddTileService(
                ComponentName(app, SosTileService::class.java),
                app.getString(R.string.tile_sos),
                Icon.createWithResource(app, R.drawable.ic_tile_sos),
                app.mainExecutor,
            ) { code ->
                if (answered) return@requestAddTileService
                answered = true
                result.success(
                    when (code) {
                        StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED -> "added"
                        StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED -> "already"
                        else -> "declined"
                    },
                )
            }
        } catch (e: RuntimeException) {
            if (!answered) {
                answered = true
                result.success("manual")
            }
        }
    }

    fun detach() {
        launch = null
    }

    /** The action an intent asks for, if it is one of [ACTIONS]. */
    fun actionOf(intent: Intent?): String? {
        val data = intent?.data ?: return null
        if (data.scheme != "ghostwave" || data.host != "open") return null
        return data.lastPathSegment?.takeIf { it in ACTIONS }
    }

    /** Longest card link taken from outside; real cards are far shorter. */
    private const val MAX_CARD_LINK = 512

    /**
     * A contact or channel card link (`ghostwave:<id>:<key>[:name]` or
     * `ghostwave-ch:<name>:<key>`) tapped in another app, as `card:<link>`.
     * Dart only shows its Add or Join confirmation; nothing is added unasked.
     */
    fun cardOf(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_VIEW) return null
        val data = intent.data ?: return null
        val card = (data.scheme == "ghostwave" && data.isOpaque) || data.scheme == "ghostwave-ch"
        val link = data.toString()
        return if (card && link.length <= MAX_CARD_LINK) "card:$link" else null
    }

    /** What an opening intent asks for: a launch action or a card. */
    fun requestOf(intent: Intent?): String? = actionOf(intent) ?: cardOf(intent)

    /** Remembers [action] and tells Dart to come and take it. */
    fun deliver(action: String) {
        synchronized(this) { pending = action }
        launch?.invokeMethod("ping", null)
    }

    /** An intent that opens the app at [action]. */
    fun openIntent(context: Context, action: String): Intent =
        Intent(Intent.ACTION_VIEW, Uri.parse("ghostwave://open/$action"), context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)

    fun widgetText(context: Context): Triple<String, String, Boolean> {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return Triple(
            p.getString("status", null) ?: "Open GhostWave to connect",
            p.getString("detail", null) ?: "",
            p.getBoolean("alert", false),
        )
    }

    fun refreshWidgets(context: Context) {
        val manager = AppWidgetManager.getInstance(context)
        val ids = manager.getAppWidgetIds(ComponentName(context, StatusWidget::class.java))
        if (ids.isNotEmpty()) StatusWidget.render(context, manager, ids)
    }
}
