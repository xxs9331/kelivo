package com.psyche.kelivo

import android.appwidget.AppWidgetManager
import android.content.Context
import android.widget.TextView
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = KelivoApplication::class, qualifiers = "zh-rCN")
class EnergyWidgetTest {
    @Test fun oneRowWidgetAllowsHorizontalResizeAndKeepsItsContent() {
        val context = RuntimeEnvironment.getApplication()
        context.resources.getXml(R.xml.energy_widget_info).use { parser ->
            while (parser.next() != org.xmlpull.v1.XmlPullParser.START_TAG) { }
            val attributes = context.resources.obtainAttributes(parser, intArrayOf(android.R.attr.resizeMode))
            assertEquals(android.appwidget.AppWidgetProviderInfo.RESIZE_HORIZONTAL, attributes.getInt(0, 0))
            attributes.recycle()
        }
        val manager = AppWidgetManager.getInstance(context)
        val host = shadowOf(manager)
        val id = host.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        EnergyWidget.update(context, JSONObject("""{"conversation":"chat","score":78,"hint":"19:00 开会"}"""))
        for (width in listOf(250, 320)) {
            val options = android.os.Bundle().apply {
                putInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, width)
                putInt(AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH, width)
                putInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 48)
                putInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 48)
            }
            manager.updateAppWidgetOptions(id, options)
            EnergyWidget().onAppWidgetOptionsChanged(context, manager, id, options)
            val view = host.getViewFor(id)
            val density = context.resources.displayMetrics.density
            view.measure(android.view.View.MeasureSpec.makeMeasureSpec((width * density).toInt(), android.view.View.MeasureSpec.EXACTLY),
                android.view.View.MeasureSpec.makeMeasureSpec((48 * density).toInt(), android.view.View.MeasureSpec.EXACTLY))
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            val score = view.findViewById<TextView>(R.id.energy_score)
            val hint = view.findViewById<TextView>(R.id.energy_hint)
            assertEquals("78", score.text.toString())
            assertEquals("19:00 开会", hint.text.toString())
            assertTrue(score.measuredHeight <= view.measuredHeight)
            assertTrue(hint.measuredWidth > 0)
        }
    }

    @Test fun scoreAndReminderSurviveRefreshAndRejectInvalidUpdates() {
        val context = RuntimeEnvironment.getApplication()
        val manager = shadowOf(AppWidgetManager.getInstance(context))
        val id = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        fun text(view: Int): String = manager.getViewFor(id).findViewById<TextView>(view).text.toString()
        fun send(args: String) = EnergyWidget.update(context, JSONObject(args).put("conversation", "diary-chat"))
        assertEquals("待评估", text(R.id.energy_score))
        send("""{"score":78,"hint":"吃午饭"}""")
        assertEquals("78", text(R.id.energy_score))
        assertEquals("B", text(R.id.energy_grade))
        assertEquals("吃午饭", text(R.id.energy_hint))
        assertThrows(IllegalArgumentException::class.java) { send("""{"score":110,"hint":"更新"}""") }
        assertThrows(IllegalArgumentException::class.java) { send("""{"score":12,"hint":"午餐\t提醒"}""") }
        send("""{"hint":"19:00 支部开会","advice":"提前看看会议议程"}""")
        assertEquals("19:00 支部开会", text(R.id.energy_hint))
        assertEquals("提前看看会议议程", text(R.id.energy_advice))
        assertEquals(android.view.View.VISIBLE, manager.getViewFor(id).findViewById<TextView>(R.id.energy_advice).visibility)
        send("""{"hint":""}""")
        assertEquals("提前看看会议议程", text(R.id.energy_hint))
        send("""{"advice":"先做会议准备","advice_until":"00:00"}""")
        assertEquals("78", text(R.id.energy_score))
        assertEquals("", text(R.id.energy_hint))
        val prefs = context.getSharedPreferences("energy_widget", Context.MODE_PRIVATE)
        assertEquals("diary-chat", prefs.getString("conversation",""))
        prefs.edit().putString("date","2000-01-01").commit()
        EnergyWidget().onUpdate(context, AppWidgetManager.getInstance(context), intArrayOf(id))
        assertEquals("待评估", text(R.id.energy_score))
    }

    @Test fun shortRowPrioritizesCommitmentAndExpiredReminderFallsBackToAdvice() {
        val context = RuntimeEnvironment.getApplication()
        val manager = AppWidgetManager.getInstance(context)
        val host = shadowOf(manager)
        val id = host.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        manager.updateAppWidgetOptions(id, android.os.Bundle().apply {
            putInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 1)
        })
        assertEquals(1, manager.getAppWidgetOptions(id).getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT))
        fun send(json: String) = EnergyWidget.update(context, JSONObject(json).put("conversation", "chat"))
        fun label(view: Int) = host.getViewFor(id).findViewById<TextView>(view)
        send("""{"daily":[{"start":"10:00","end":"11:00","text":"上传昨晚睡眠截图"}],"hint":"19:00 支部开会","advice":"先看议程"}""")
        assertEquals("19:00 支部开会", label(R.id.energy_hint).text.toString())
        assertEquals(android.view.View.GONE, label(R.id.energy_advice).visibility)
        assertThrows(IllegalArgumentException::class.java) { send("""{"hint":"错误的更新","hint_until":"25:00"}""") }
        assertEquals("19:00 支部开会", label(R.id.energy_hint).text.toString())
        send("""{"daily":[],"hint":"19:00 支部开会","hint_until":"00:00","advice":"看看下一项安排","advice_until":"23:59"}""")
        if (java.time.LocalTime.now().isBefore(java.time.LocalTime.of(23, 59))) {
            assertEquals("看看下一项安排", label(R.id.energy_hint).text.toString())
        }
    }

    @Test fun perWidgetOpacityDoesNotFadeTheScore() {
        val context = RuntimeEnvironment.getApplication()
        val manager = shadowOf(AppWidgetManager.getInstance(context))
        val first = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        val second = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        EnergyWidget.style(context,first).edit().putInt("opacity",0)
            .putInt("background",android.graphics.Color.BLUE).putInt("text",android.graphics.Color.WHITE).commit()
        EnergyWidget.render(context)
        fun background(id:Int) = manager.getViewFor(id).findViewById<android.widget.ImageView>(R.id.energy_background)
        assertEquals(0, background(first).imageAlpha)
        assertEquals(255, background(second).imageAlpha)
        for (score in listOf(41, 55, 78, 90)) {
            EnergyWidget.update(context, JSONObject().put("conversation", "chat").put("score", score))
            val badge = manager.getViewFor(first).findViewById<TextView>(R.id.energy_grade)
            val grade = EnergyWidget.grade(score)
            assertEquals(grade, badge.text.toString())
            assertEquals(grade + "档", badge.contentDescription)
            assertEquals(EnergyWidget.gradeColor(grade), badge.currentTextColor)
            assertNull(badge.background)
            val surface = android.graphics.Color.rgb(8, 6, 39)
            assertTrue((android.graphics.Color.luminance(badge.currentTextColor) + 0.05) /
                (android.graphics.Color.luminance(surface) + 0.05) >= 4.5)
            assertEquals(0, background(first).imageAlpha)
        }
        assertEquals(android.graphics.Color.WHITE, manager.getViewFor(first).findViewById<TextView>(R.id.energy_score).currentTextColor)
    }

    @Test fun sizesApplyToEachTextAndEachWidgetIndependently() {
        val context = RuntimeEnvironment.getApplication()
        val manager = shadowOf(AppWidgetManager.getInstance(context))
        val first = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        val second = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        EnergyWidget.style(context, first).edit()
            .putInt("scoreSize", 32).putInt("gradeSize", 13).putInt("hintSize", 19).commit()
        EnergyWidget.update(context, JSONObject("""{"conversation":"chat","score":78,"hint":"吃午饭"}"""))
        fun assertSize(widget: Int, view: Int, expected: Int) {
            val label = manager.getViewFor(widget).findViewById<TextView>(view)
            val pixels = android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP,
                expected.toFloat(), context.resources.displayMetrics)
            assertEquals(pixels, label.textSize, 0.01f)
        }
        assertSize(first, R.id.energy_score, 32)
        assertSize(first, R.id.energy_grade, 13)
        assertSize(first, R.id.energy_hint, 19)
        assertSize(second, R.id.energy_score, 36)
        assertSize(second, R.id.energy_hint, 15)
    }

    @Test fun settingsAcceptTypedSizeAndPickedColor() {
        val context = RuntimeEnvironment.getApplication()
        val manager = shadowOf(AppWidgetManager.getInstance(context))
        val id = 93
        manager.addBoundWidget(id, android.appwidget.AppWidgetProviderInfo().apply {
            provider = android.content.ComponentName(context, EnergyWidget::class.java)
            initialLayout = R.layout.energy_widget
        })
        val intent = android.content.Intent(context, EnergyWidgetSettings::class.java)
            .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
        val activity = org.robolectric.Robolectric.buildActivity(EnergyWidgetSettings::class.java, intent).setup().get()
        fun buttons(label: Int): List<android.view.View> {
            val views = ArrayList<android.view.View>()
            activity.window.decorView.findViewsWithText(views, activity.getString(label), android.view.View.FIND_VIEWS_WITH_TEXT)
            return views
        }
        val size = activity.findViewById<android.widget.EditText>(R.id.energy_edit_score_size)
        val save = buttons(R.string.energy_save).single()
        size.setText("0")
        save.performClick()
        assertNotNull(size.error)
        size.setText("34")
        buttons(R.string.energy_white).first().performClick()
        assertEquals(EnergyWidget.letterColor("B", android.graphics.Color.WHITE, EnergyWidget.defaultBackground, 100), activity.findViewById<TextView>(R.id.energy_grade).currentTextColor)
        val preview = activity.findViewById<android.view.View>(R.id.energy_background).parent as android.view.View
        val backdrop = (preview.background as android.graphics.drawable.ColorDrawable).color
        assertTrue(android.graphics.Color.luminance(backdrop) < 0.18)
        buttons(R.string.energy_pick).last().performClick()
        val picker = org.robolectric.shadows.ShadowAlertDialog.getLatestAlertDialog()
        val colors = ArrayList<android.view.View>()
        picker.window!!.decorView.findViewsWithText(colors, "#387CC2", android.view.View.FIND_VIEWS_WITH_CONTENT_DESCRIPTION)
        colors.single().performClick()
        picker.getButton(android.app.AlertDialog.BUTTON_POSITIVE).performClick()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        save.performClick()
        val prefs = EnergyWidget.style(context,id)
        assertEquals(34,prefs.getInt("scoreSize",0))
        assertEquals(android.graphics.Color.WHITE,prefs.getInt("text",0))
        assertEquals(android.graphics.Color.parseColor("#387CC2"),prefs.getInt("background",0))
    }

    @Test fun compactLayoutShowsTimedItemsInOrderAndHonorsSavedSize() {
        val context = RuntimeEnvironment.getApplication()
        val manager = shadowOf(AppWidgetManager.getInstance(context))
        val id = manager.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        val style = EnergyWidget.style(context, id)
        style.edit().putInt("gradeSize", 30).putInt("scoreSize", 30).commit()
        assertEquals(15, EnergyWidget.letterSize(style))
        style.edit().putBoolean("compactLetter", true).commit()
        assertEquals(30, EnergyWidget.letterSize(style))
        EnergyWidget.update(context, JSONObject("""{"conversation":"chat","score":41,"hint":"19:00 开会 · 18:30 吃饭"}"""))
        val root = manager.getViewFor(id)
        assertEquals("19:00 开会 · 18:30 吃饭", root.findViewById<TextView>(R.id.energy_hint).text.toString())
        assertEquals("", root.findViewById<TextView>(R.id.energy_advice).text.toString())
        assertEquals(android.view.View.VISIBLE, root.findViewById<android.view.View>(R.id.energy_divider).visibility)
        EnergyWidget.update(context, JSONObject("""{"conversation":"chat","hint":""}"""))
        assertEquals(android.view.View.GONE, manager.getViewFor(id).findViewById<android.view.View>(R.id.energy_divider).visibility)
    }

    @Test fun toolAcceptsTheOriginalMultilineReminderAndAdvice() {
        val context = RuntimeEnvironment.getApplication()
        val host = shadowOf(AppWidgetManager.getInstance(context))
        val id = host.createWidget(EnergyWidget::class.java, R.layout.energy_widget)
        val reminder = "19:00 支部党员大会\n18:30 先吃晚饭"
        fun send(args: JSONObject) = EnergyWidget.update(context, args.put("conversation", "chat"))
        fun label(view: Int) = host.getViewFor(id).findViewById<TextView>(view).text.toString()
        assertTrue(JSONObject(send(JSONObject().put("hint", reminder))).getBoolean("updated"))
        assertEquals(reminder, context.getSharedPreferences("energy_widget", Context.MODE_PRIVATE).getString("hint", null))
        assertEquals("19:00 支部党员大会", label(R.id.energy_hint))
        assertEquals("18:30 先吃晚饭", label(R.id.energy_advice))
        send(JSONObject().put("hint", "").put("advice", "先吃晚饭\r\n提醒 · 再看议程"))
        assertEquals("先吃晚饭", label(R.id.energy_hint))
        assertEquals("提醒 · 再看议程", label(R.id.energy_advice))
    }

    @Test fun gradesAndTimeWindowsUseTheAgreedBoundaries() {
        assertEquals(listOf("D","C","C","B","B","A","A"), listOf(44,45,64,65,84,85,100).map(EnergyWidget::grade))
        val colors = listOf("A", "B", "C", "D").map(EnergyWidget::gradeColor)
        assertEquals(4, colors.distinct().size)
        assertTrue(EnergyWidget.slot("12:00","13:00","12:00"))
        assertFalse(EnergyWidget.slot("12:00","13:00","13:00"))
    }
}
