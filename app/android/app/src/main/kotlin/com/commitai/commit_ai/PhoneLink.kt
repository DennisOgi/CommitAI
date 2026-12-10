package com.commitai.commit_ai

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.telecom.Call
import android.telecom.CallScreeningService
import android.telephony.TelephonyManager
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Commit Call working with the phone's own calls (Truecaller-style), without opening the app:
 *  - caller ID: when someone the user knows through Commit Call rings their normal number, a card
 *    says who it is and what's still open with them;
 *  - after the call: "Any commitments on that call?" opens the app to add one.
 *
 * The app writes a small directory file (phone number → name and a one-line summary of open
 * commitments) whenever it refreshes, so all of this works offline and without the app running.
 * Ordinary SIM calls are never recorded: Android doesn't allow apps to capture their audio.
 */
object PhoneLink {
    private const val FILE = "phone_directory.json"
    private const val PREFS = "commitai_phone_link"
    private const val CHANNEL = "caller_id"
    const val CARD_ID = 7301
    const val AFTER_ID = 7302

    data class Person(val name: String, val note: String, val work: Boolean, val userId: String?)

    fun writeDirectory(ctx: Context, json: String) {
        File(ctx.filesDir, FILE).writeText(json)
    }

    fun clear(ctx: Context) {
        File(ctx.filesDir, FILE).delete()
        prefs(ctx).edit().clear().apply()
    }

    /** Last 9 digits: matches "+234 803 …", "0803 …" and "803 …" as the same number. */
    fun key(number: String?): String? {
        val d = (number ?: "").filter { it.isDigit() }
        return if (d.length < 7) null else d.takeLast(9)
    }

    fun lookup(ctx: Context, number: String?): Person? {
        val k = key(number) ?: return null
        val f = File(ctx.filesDir, FILE)
        if (!f.exists()) return null
        return try {
            val root = JSONObject(f.readText())
            if (!root.optBoolean("caller_id", true)) return null
            val people: JSONArray = root.optJSONArray("people") ?: return null
            for (i in 0 until people.length()) {
                val p = people.getJSONObject(i)
                if (key(p.optString("phone")) == k) {
                    return Person(
                        p.optString("name", "Someone you know"),
                        p.optString("note", ""),
                        p.optBoolean("work", false),
                        p.optString("user_id").ifEmpty { null },
                    )
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun channel(ctx: Context): NotificationManager {
        val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && nm.getNotificationChannel(CHANNEL) == null) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, "Caller ID and after-call notes", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Who is calling your phone number, and a quick way to note commitments after the call"
                    setSound(null, null) // the phone is already ringing
                    enableVibration(false)
                }
            )
        }
        return nm
    }

    private fun openApp(ctx: Context, extras: Map<String, String>, request: Int): PendingIntent {
        val i = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            for ((k, v) in extras) putExtra(k, v)
        }
        return PendingIntent.getActivity(ctx, request, i, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    }

    /** "Bello Foods is calling · 2 open: revised quote due Fri". */
    fun showCallerCard(ctx: Context, number: String, p: Person) {
        val nm = channel(ctx)
        val n = NotificationCompat.Builder(ctx, CHANNEL)
            .setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("${p.name} is calling")
            .setContentText(p.note.ifEmpty { if (p.work) "Work contact on Commit Call" else "On Commit Call" })
            .setStyle(NotificationCompat.BigTextStyle().bigText(p.note.ifEmpty { "On Commit Call" }))
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setTimeoutAfter(90_000)
            .setAutoCancel(true)
            .setContentIntent(openApp(ctx, mapOf("phonelink" to "person", "phone" to number, "name" to p.name), 1))
            .build()
        nm.notify(CARD_ID, n)
    }

    /** "Call with Bello Foods ended · Any commitments? [Add commitment]". */
    fun showAfterCall(ctx: Context, number: String, name: String) {
        val nm = channel(ctx)
        val add = openApp(ctx, mapOf("phonelink" to "after_call", "phone" to number, "name" to name), 2)
        val n = NotificationCompat.Builder(ctx, CHANNEL)
            .setSmallIcon(android.R.drawable.sym_call_outgoing)
            .setContentTitle("Call with $name ended")
            .setContentText("Did anyone promise anything? Note it so you get reminded.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setTimeoutAfter(30 * 60_000L)
            .setContentIntent(add)
            .addAction(0, "Add commitment", add)
            .build()
        nm.cancel(CARD_ID)
        nm.notify(AFTER_ID, n)
    }
}

/**
 * Android's caller-ID hook (the user turns it on as "Caller ID & spam app"). It never blocks or
 * silences anything: it only recognises the number and shows the card.
 */
class CallerIdService : CallScreeningService() {
    override fun onScreenCall(details: Call.Details) {
        try {
            val incoming = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                details.callDirection == Call.Details.DIRECTION_INCOMING
            val number = details.handle?.schemeSpecificPart
            if (incoming && number != null) {
                val p = PhoneLink.lookup(this, number)
                if (p != null) {
                    PhoneLink.showCallerCard(this, number, p)
                    PhoneLink.prefs(this).edit()
                        .putString("last_number", number)
                        .putString("last_name", p.name)
                        .putLong("last_at", System.currentTimeMillis())
                        .putBoolean("last_answered", false)
                        .apply()
                }
            }
        } finally {
            respondToCall(details, CallResponse.Builder().build()) // always let the call ring normally
        }
    }
}

/**
 * Notices when a recognised call is answered and then ends, to offer the after-call note.
 * (Only calls Commit Call recognised: it never reads the call log.)
 */
class PhoneStateReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val prefs = PhoneLink.prefs(ctx)
        val number = prefs.getString("last_number", null) ?: return
        val fresh = System.currentTimeMillis() - prefs.getLong("last_at", 0) < 4 * 3600_000L
        when (intent.getStringExtra(TelephonyManager.EXTRA_STATE)) {
            TelephonyManager.EXTRA_STATE_OFFHOOK -> if (fresh) {
                prefs.edit().putBoolean("last_answered", true).apply()
                (ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(PhoneLink.CARD_ID)
            }
            TelephonyManager.EXTRA_STATE_IDLE -> {
                val answered = prefs.getBoolean("last_answered", false)
                (ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(PhoneLink.CARD_ID)
                prefs.edit().remove("last_number").remove("last_answered").apply()
                if (fresh && answered) PhoneLink.showAfterCall(ctx, number, prefs.getString("last_name", null) ?: "your contact")
            }
        }
    }
}
