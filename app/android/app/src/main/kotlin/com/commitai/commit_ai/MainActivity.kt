package com.commitai.commit_ai

import android.app.role.RoleManager
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private var phoneLink: MethodChannel? = null
    private var pending: Map<String, Any>? = null // opened from Contacts / a notification before Flutter asked
    private var roleResult: MethodChannel.Result? = null
    private val main = Handler(Looper.getMainLooper())

    companion object {
        private const val ROLE_REQUEST = 4711
    }

    /** What the app was opened for: a Contacts "Commit Call" row, or a caller-ID / after-call notification. */
    private fun linkAction(intent: Intent?): Map<String, Any>? {
        ContactsLink.fromIntent(this, intent)?.let { return it }
        val kind = intent?.getStringExtra("phonelink") ?: return null
        intent.removeExtra("phonelink") // handle once, not again on rotation
        return mapOf("action" to kind, "phone" to (intent.getStringExtra("phone") ?: ""), "name" to (intent.getStringExtra("name") ?: ""))
    }

    private fun callerIdOn(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
        (getSystemService(RoleManager::class.java)?.isRoleHeld(RoleManager.ROLE_CALL_SCREENING) == true)

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val action = linkAction(intent) ?: return
        val ch = phoneLink
        if (ch != null) ch.invokeMethod("open", action) else pending = action
    }

    @Deprecated("Activity result for the caller-ID role request")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == ROLE_REQUEST) {
            roleResult?.success(callerIdOn())
            roleResult = null
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        CalendarBridge(this).attach(flutterEngine.dartExecutor.binaryMessenger)
        pending = linkAction(intent)
        phoneLink = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "commitai/phone_link").also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "status" -> result.success(mapOf(
                        "callerIdSupported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q),
                        "callerId" to callerIdOn(),
                    ))
                    "requestCallerId" -> {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return@setMethodCallHandler result.success(false)
                        if (callerIdOn()) return@setMethodCallHandler result.success(true)
                        val rm = getSystemService(RoleManager::class.java)
                        if (rm == null || !rm.isRoleAvailable(RoleManager.ROLE_CALL_SCREENING)) {
                            return@setMethodCallHandler result.success(false)
                        }
                        roleResult?.success(false)
                        roleResult = result
                        @Suppress("DEPRECATION")
                        startActivityForResult(rm.createRequestRoleIntent(RoleManager.ROLE_CALL_SCREENING), ROLE_REQUEST)
                    }
                    "writeDirectory" -> {
                        PhoneLink.writeDirectory(this, call.argument<String>("json") ?: "{}")
                        result.success(true)
                    }
                    "syncContacts" -> {
                        val json = call.argument<String>("json") ?: "[]"
                        Thread {
                            val out = try { ContactsLink.sync(this, json) } catch (e: Exception) { -1 }
                            main.post { result.success(out) }
                        }.start()
                    }
                    "clear" -> {
                        PhoneLink.clear(this)
                        Thread { try { ContactsLink.clear(this) } catch (_: Exception) {} }.start()
                        result.success(true)
                    }
                    "takePending" -> {
                        result.success(pending)
                        pending = null
                    }
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "commitai/call_service").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    // Keeps the microphone alive while a call is on and the screen is locked / app in background.
                    "start" -> {
                        val intent = Intent(this, CallService::class.java)
                        intent.putExtra("peer", call.argument<String>("peer") ?: "")
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
                    }
                    "stop" -> stopService(Intent(this, CallService::class.java))
                    "standby" -> {
                        val intent = Intent(this, StandbyService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
                    }
                    "standbyStop" -> stopService(Intent(this, StandbyService::class.java))
                    "ring" -> CallAlerts.startRinging(
                        this,
                        call.argument<String>("caller") ?: "Incoming call",
                        call.argument<Boolean>("work") ?: false,
                    )
                    "stopRing" -> CallAlerts.stopRinging(this)
                    "speak" -> {
                        Speaker.speak(this, call.argument<String>("text") ?: "") { ok -> result.success(ok) }
                        return@setMethodCallHandler   // answers when it has finished speaking
                    }
                    "stopSpeaking" -> Speaker.stop()
                    "calling" -> CallAlerts.startCalling()
                    "ringback" -> CallAlerts.startRingback()
                    "stopRingback" -> CallAlerts.stopRingback()
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("call_service", e.message, null)
            }
        }
    }

    override fun onDestroy() {
        CallAlerts.stopRinging(this)
        CallAlerts.stopRingback()
        if (isFinishing) stopService(Intent(this, StandbyService::class.java))
        super.onDestroy()
    }
}
