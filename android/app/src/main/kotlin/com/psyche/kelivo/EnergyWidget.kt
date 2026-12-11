package com.psyche.kelivo

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.SharedPreferences
import android.content.Context
import android.graphics.Color
import android.content.Intent
import android.view.View
import android.os.Bundle
import android.util.TypedValue
import android.widget.RemoteViews
import org.json.JSONArray
import org.json.JSONObject
import java.time.LocalTime
import java.time.ZonedDateTime

class EnergyWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = render(context)

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, appWidgetId: Int, newOptions: Bundle) = render(context)

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            REFRESH, Intent.ACTION_MY_PACKAGE_REPLACED, Intent.ACTION_DATE_CHANGED, Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED -> render(context)
            else -> super.onReceive(context, intent)
        }
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        for (id in ids) style(context,id).edit().clear().apply()
    }

    override fun onDisabled(context: Context) {
        context.getSystemService(AlarmManager::class.java).cancel(refreshIntent(context))
    }

    companion object {
        private const val REFRESH = "com.psyche.kelivo.ENERGY_REFRESH"
        private val clock = Regex("(?:[01][0-9]|2[0-3]):[0-5][0-9]")
        private fun prefs(context: Context) = context.getSharedPreferences("energy_widget", Context.MODE_PRIVATE)
        private fun refreshIntent(context: Context) = PendingIntent.getBroadcast(context, 116,
            Intent(context, EnergyWidget::class.java).setAction(REFRESH),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

        internal fun grade(score: Int): String = when {
            score >= 85 -> "A"
            score >= 65 -> "B"
            score >= 45 -> "C"
            else -> "D"
        }

        internal fun gradeColor(grade: String) = when (grade) {
            "A" -> Color.rgb(93, 229, 188)
            "B" -> Color.rgb(132, 190, 255)
            "C" -> Color.rgb(255, 200, 94)
            else -> Color.rgb(255, 142, 145)
        }

        internal fun letterColor(grade: String, foreground: Int, background: Int, opacity: Int): Int {
            val darkSurface = if (opacity >= 70) Color.luminance(background) < 0.18 else Color.luminance(foreground) > 0.18
            if (darkSurface) return gradeColor(grade)
            return when (grade) {
                "A" -> Color.rgb(17, 103, 76)
                "B" -> Color.rgb(35, 85, 146)
                "C" -> Color.rgb(128, 78, 8)
                else -> Color.rgb(151, 56, 68)
            }
        }

        internal fun letterSize(settings: SharedPreferences): Int {
            val old = settings.getInt("gradeSize", 14)
            val score = settings.getInt("scoreSize", 36)
            return if (!settings.getBoolean("compactLetter", false) && old * 4 >= score * 3)
                (score / 2).coerceIn(sizeRange) else old
        }


        private fun widgetText(value: Any?, allowEmpty: Boolean = false): String {
            require(value is String && value.none { it.isISOControl() && it != '\n' && it != '\r' }) {
                "widget text contains an unsupported control character"
            }
            val text = value.lineSequence().map(String::trim).filter(String::isNotEmpty).joinToString("\n")
            require(allowEmpty || text.isNotEmpty()) { "widget text is required" }
            return text
        }

        internal fun fitsTwoLines(context: Context, sp: Int, heightDp: Int): Boolean {
            val metrics = context.resources.displayMetrics
            val paint = android.graphics.Paint().apply { textSize = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, sp.toFloat(), metrics) }
            return 2 * kotlin.math.ceil(maxOf(paint.fontSpacing, paint.textSize)) <= heightDp * metrics.density
        }

        internal fun slot(start: String, end: String, time: String) = time >= start && time < end

        private fun active(daily: JSONArray, now: ZonedDateTime): JSONObject? {
            val time = now.toLocalTime().toString().take(5)
            for (i in 0 until daily.length()) {
                val row = daily.getJSONObject(i)
                if (slot(row.getString("start"), row.getString("end"), time)) return row
            }
            return null
        }

        @Synchronized
        fun update(context: Context, args: JSONObject, manualText: Boolean = false): String {
            val store = prefs(context)
            val edit = store.edit()
            if (manualText) {
                require(args.keys().asSequence().all { it in setOf("hint", "advice", "hint_until", "advice_until") })
            } else {
                val id = args.getString("conversation")
                require(id.isNotBlank() && id.length <= 200)
                edit.putString("conversation", id)
            }
            require(listOf("score","hint","advice","daily").any(args::has))
            val now = ZonedDateTime.now()
            if (args.has("score")) {
                val score = args.get("score")
                require(score is Int && score in 0..100) { "score must be an integer from 0 to 100" }
                edit.putInt("score", score).putString("date", now.toLocalDate().toString())
            }
            val daily = if (args.has("daily")) args.getJSONArray("daily") else JSONArray(store.getString("daily", "[]"))
            if (args.has("daily")) {
                var previousEnd = ""
                for (i in 0 until daily.length()) {
                    val row = daily.getJSONObject(i)
                    val start = row.getString("start")
                    val end = row.getString("end")
                    require(clock.matches(start) && clock.matches(end) && start < end && start >= previousEnd) {
                        "daily windows must be ordered, same-day and non-overlapping"
                    }
                    previousEnd = end
                    row.put("text", widgetText(row.get("text")))
                }
                edit.putString("daily", daily.toString()).remove("hintDate")
            }
            var defaultUntil = active(daily, now)?.getString("end") ?: (0 until daily.length())
                .map { daily.getJSONObject(it).getString("start") }
                .firstOrNull { it > now.toLocalTime().toString().take(5) } ?: "24:00"
            for (key in listOf("hint", "advice")) {
                val deadline = "${key}_until"
                require(!args.has(deadline) || (args.has(key) && clock.matches(args.getString(deadline)))) {
                    "$deadline requires $key and local HH:mm"
                }
                if (!args.has(key)) continue
                val value = widgetText(args.get(key), allowEmpty = true)
                val until = args.optString(deadline, defaultUntil)
                if (key == "hint") defaultUntil = until
                val untilKey = if (key == "hint") "until" else "adviceUntil"
                edit.putString(key, value).putString("${key}Date", now.toLocalDate().toString()).putString(untilKey, until)
            }
            check(edit.commit()) { "widget state could not be saved" }
            render(context)
            return JSONObject().put("updated", true).toString()
        }

        internal val sizeRange = 8..48
        internal fun style(context: Context, id: Int) = context.getSharedPreferences("energy_style_$id", Context.MODE_PRIVATE)
        internal val defaultText = Color.rgb(22,54,47)
        internal val defaultBackground = Color.rgb(235,244,239)

        @Synchronized
        internal fun panel(context: Context): String {
            val store = prefs(context)
            val today = ZonedDateTime.now()
            val date = today.toLocalDate().toString()
            val time = today.toLocalTime().toString().take(5)
            val hintActive = store.getString("hintDate", "") == date && time < store.getString("until", "").orEmpty()
            val adviceActive = store.getString("adviceDate", "") == date && time < store.getString("adviceUntil", "").orEmpty()
            return JSONObject().apply {
                put("conversation", store.getString("conversation", ""))
                if (store.getString("date", "") == date) put("score", store.getInt("score", -1))
                put("hint", if (hintActive) store.getString("hint", "") else active(JSONArray(store.getString("daily", "[]")), today)?.optString("text").orEmpty())
                put("advice", if (adviceActive) store.getString("advice", "") else "")
                if (hintActive) put("hint_until", store.getString("until", ""))
                if (adviceActive) put("advice_until", store.getString("adviceUntil", ""))
            }.toString()
        }

        @Synchronized
        internal fun render(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, EnergyWidget::class.java))
            if (ids.isEmpty()) return
            val store = prefs(context)
            val now = ZonedDateTime.now()
            val today = now.toLocalDate()
            val daily = JSONArray(store.getString("daily", "[]"))
            val overrideUntil = store.getString("until", "") ?: ""
            val hint = if (store.getString("hintDate", "") == today.toString() && now.toLocalTime().toString().take(5) < overrideUntil)
                store.getString("hint", "") else active(daily, now)?.getString("text")
            val adviceUntil = store.getString("adviceUntil", "").orEmpty()
            val advice = if (store.getString("adviceDate", "") == today.toString() && now.toLocalTime().toString().take(5) < adviceUntil)
                store.getString("advice", "").orEmpty() else ""
            val score = store.getInt("score", -1).takeIf { it >= 0 && store.getString("date", "") == today.toString() }
            val base = RemoteViews(context.packageName, R.layout.energy_widget)
            base.setTextViewText(R.id.energy_score, score?.toString() ?: context.getString(R.string.energy_pending))
            val letter = score?.let(::grade)
            base.setTextViewText(R.id.energy_grade, letter.orEmpty())
            base.setContentDescription(R.id.energy_grade, letter?.let { context.getString(R.string.energy_grade, it) })
            base.setViewVisibility(R.id.energy_grade, if (letter == null) View.GONE else View.VISIBLE)
            base.setViewVisibility(R.id.energy_divider, if (hint.isNullOrBlank() && advice.isEmpty()) View.GONE else View.VISIBLE)
            val lines = (hint.orEmpty().lines() + advice.lines()).filter(String::isNotEmpty)
            val app = context.applicationContext as KelivoApplication
            val open = app.backgroundRuntime.openIntent("kelivo:energy-panel")
            base.setOnClickPendingIntent(R.id.energy_card, PendingIntent.getActivity(context, 116, open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            for (id in ids) {
                val views = base.clone()
                val settings = style(context,id)
                val height = manager.getAppWidgetOptions(id).getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 54)
                val twoLines = fitsTwoLines(context, settings.getInt("hintSize", 15).coerceIn(sizeRange), height)
                val showSecond = twoLines && lines.size > 1
                views.setTextViewText(R.id.energy_hint, lines.firstOrNull().orEmpty())
                views.setTextViewText(R.id.energy_advice, lines.getOrNull(1).orEmpty())
                views.setViewVisibility(R.id.energy_advice, if (showSecond) View.VISIBLE else View.GONE)
                views.setInt(R.id.energy_hint, "setMaxLines", if (twoLines && !showSecond) 2 else 1)
                for ((view, key, fallback) in listOf(
                    Triple(R.id.energy_score, "scoreSize", if (score == null) 20 else 36),
                    Triple(R.id.energy_hint, "hintSize", 15),
                    Triple(R.id.energy_advice, "hintSize", 15)
                )) {
                    val size = settings.getInt(key, fallback).coerceIn(sizeRange)
                    views.setTextViewTextSize(view, android.util.TypedValue.COMPLEX_UNIT_SP, size.toFloat())
                }
                views.setTextViewTextSize(R.id.energy_grade, TypedValue.COMPLEX_UNIT_SP, letterSize(settings).toFloat())
                val color = settings.getInt("text",defaultText)
                if (letter != null) views.setTextColor(R.id.energy_grade, letterColor(letter, color,
                    settings.getInt("background", defaultBackground), settings.getInt("opacity", 100)))
                views.setInt(R.id.energy_divider, "setBackgroundColor", (color and 0xffffff) or 0x48000000)
                for (label in listOf(R.id.energy_score,R.id.energy_hint,R.id.energy_advice)) views.setTextColor(label,color)
                views.setInt(R.id.energy_background,"setColorFilter",settings.getInt("background",defaultBackground))
                views.setInt(R.id.energy_background,"setImageAlpha",settings.getInt("opacity",100)*255/100)
                manager.updateAppWidget(id, views)
            }
            var next = today.plusDays(1).atStartOfDay(now.zone)
            for (i in 0 until daily.length()) {
                val row = daily.getJSONObject(i)
                for (key in listOf("start", "end")) {
                    val boundary = today.atTime(LocalTime.parse(row.getString(key))).atZone(now.zone)
                    if (boundary > now && boundary < next) next = boundary
                }
            }
            for (until in listOf(overrideUntil, adviceUntil).filter(clock::matches)) {
                val boundary = today.atTime(LocalTime.parse(until)).atZone(now.zone)
                if (boundary > now && boundary < next) next = boundary
            }
            context.getSystemService(AlarmManager::class.java).set(AlarmManager.RTC, next.toInstant().toEpochMilli(), refreshIntent(context))
        }
    }
}
