package com.commitai.commit_ai

import android.app.Activity
import android.content.ContentUris
import android.content.ContentValues
import android.provider.CalendarContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone

/**
 * The phone's calendar (Android CalendarContract), for the Agenda screen:
 * read appointments in a date range, and add appointments / reminders the user creates in
 * Commit Call. Needs READ_CALENDAR / WRITE_CALENDAR, asked from Dart before any call.
 */
class CalendarBridge(private val activity: Activity) {
    fun attach(messenger: BinaryMessenger) {
        MethodChannel(messenger, "commitai/calendar").setMethodCallHandler { call, result ->
            // Calendar queries can be slow: off the UI thread.
            Thread {
                try {
                    val value: Any? = when (call.method) {
                        "calendars" -> calendars()
                        "events" -> events(call.argument<Number>("from")!!.toLong(), call.argument<Number>("to")!!.toLong())
                        "create" -> create(call.arguments as Map<*, *>)
                        "delete" -> delete(call.argument<Number>("id")!!.toLong())
                        else -> {
                            activity.runOnUiThread { result.notImplemented() }
                            return@Thread
                        }
                    }
                    activity.runOnUiThread { result.success(value) }
                } catch (e: SecurityException) {
                    activity.runOnUiThread { result.error("permission", "Calendar access isn't allowed.", null) }
                } catch (e: Exception) {
                    activity.runOnUiThread { result.error("calendar", e.message, null) }
                }
            }.start()
        }
    }

    private fun calendars(): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        val cols = arrayOf(
            CalendarContract.Calendars._ID,
            CalendarContract.Calendars.CALENDAR_DISPLAY_NAME,
            CalendarContract.Calendars.ACCOUNT_NAME,
            CalendarContract.Calendars.CALENDAR_COLOR,
            CalendarContract.Calendars.IS_PRIMARY,
            CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL,
            CalendarContract.Calendars.VISIBLE,
        )
        activity.contentResolver.query(CalendarContract.Calendars.CONTENT_URI, cols, null, null, null)?.use { c ->
            while (c.moveToNext()) {
                out.add(mapOf(
                    "id" to c.getLong(0),
                    "name" to c.getString(1),
                    "account" to c.getString(2),
                    "color" to c.getInt(3),
                    "primary" to (c.getInt(4) == 1),
                    "writable" to (c.getInt(5) >= CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR),
                    "visible" to (c.getInt(6) == 1),
                ))
            }
        }
        return out
    }

    private fun events(from: Long, to: Long): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon().also {
            ContentUris.appendId(it, from)
            ContentUris.appendId(it, to)
        }.build()
        val cols = arrayOf(
            CalendarContract.Instances.EVENT_ID,
            CalendarContract.Instances.TITLE,
            CalendarContract.Instances.DESCRIPTION,
            CalendarContract.Instances.EVENT_LOCATION,
            CalendarContract.Instances.BEGIN,
            CalendarContract.Instances.END,
            CalendarContract.Instances.ALL_DAY,
            CalendarContract.Instances.DISPLAY_COLOR,
            CalendarContract.Instances.CALENDAR_DISPLAY_NAME,
            CalendarContract.Instances.HAS_ALARM,
            CalendarContract.Instances.CALENDAR_ID,
        )
        activity.contentResolver.query(
            uri, cols, "${CalendarContract.Instances.VISIBLE} = 1", null, "${CalendarContract.Instances.BEGIN} ASC"
        )?.use { c ->
            while (c.moveToNext() && out.size < 2000) {
                out.add(mapOf(
                    "id" to c.getLong(0),
                    "title" to (c.getString(1) ?: "(No title)"),
                    "description" to c.getString(2),
                    "location" to c.getString(3),
                    "begin" to c.getLong(4),
                    "end" to c.getLong(5),
                    "allDay" to (c.getInt(6) == 1),
                    "color" to c.getInt(7),
                    "calendar" to c.getString(8),
                    "hasAlarm" to (c.getInt(9) == 1),
                    "calendarId" to c.getLong(10),
                ))
            }
        }
        return out
    }

    /** The calendar new appointments go to: the one asked for, else the primary writable one. */
    private fun targetCalendar(requested: Long?): Long {
        val all = calendars().filter { it["writable"] == true }
        if (requested != null && all.any { it["id"] == requested }) return requested
        val pick = all.firstOrNull { it["primary"] == true && it["visible"] == true }
            ?: all.firstOrNull { it["visible"] == true }
            ?: all.firstOrNull()
            ?: throw IllegalStateException("No calendar on this phone can take new appointments.")
        return pick["id"] as Long
    }

    private fun create(a: Map<*, *>): Long {
        val start = (a["start"] as Number).toLong()
        val end = (a["end"] as Number?)?.toLong() ?: (start + 30 * 60 * 1000)
        val values = ContentValues().apply {
            put(CalendarContract.Events.CALENDAR_ID, targetCalendar((a["calendarId"] as Number?)?.toLong()))
            put(CalendarContract.Events.TITLE, a["title"] as String)
            put(CalendarContract.Events.DESCRIPTION, a["description"] as String?)
            put(CalendarContract.Events.EVENT_LOCATION, a["location"] as String?)
            put(CalendarContract.Events.DTSTART, start)
            put(CalendarContract.Events.DTEND, end)
            put(CalendarContract.Events.EVENT_TIMEZONE, TimeZone.getDefault().id)
            put(CalendarContract.Events.HAS_ALARM, if ((a["reminders"] as List<*>?).isNullOrEmpty()) 0 else 1)
        }
        val uri = activity.contentResolver.insert(CalendarContract.Events.CONTENT_URI, values)
            ?: throw IllegalStateException("The calendar didn't accept the appointment.")
        val id = ContentUris.parseId(uri)
        for (m in (a["reminders"] as List<*>?).orEmpty()) {
            activity.contentResolver.insert(CalendarContract.Reminders.CONTENT_URI, ContentValues().apply {
                put(CalendarContract.Reminders.EVENT_ID, id)
                put(CalendarContract.Reminders.MINUTES, (m as Number).toInt())
                put(CalendarContract.Reminders.METHOD, CalendarContract.Reminders.METHOD_ALERT)
            })
        }
        return id
    }

    private fun delete(id: Long): Boolean =
        activity.contentResolver.delete(ContentUris.withAppendedId(CalendarContract.Events.CONTENT_URI, id), null, null) > 0
}
