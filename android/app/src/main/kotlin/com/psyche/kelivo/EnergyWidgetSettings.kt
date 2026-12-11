package com.psyche.kelivo

import android.app.AlertDialog
import android.app.Activity
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Intent
import android.graphics.Color
import android.content.res.ColorStateList
import android.text.InputType
import android.os.Bundle
import android.text.Editable
import android.text.TextWatcher
import android.view.Gravity
import android.widget.*
import java.util.Locale

class EnergyWidgetSettings : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)
        val reply = Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
        setResult(RESULT_CANCELED, reply)
        if (AppWidgetManager.getInstance(this).getAppWidgetInfo(id)?.provider != ComponentName(this, EnergyWidget::class.java)) {
            finish()
            return
        }
        val settings = EnergyWidget.style(this,id)
        val padding = (20 * resources.displayMetrics.density).toInt()
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding,padding,padding,padding)
        }
        setContentView(ScrollView(this).apply { addView(panel) })
        val preview = layoutInflater.inflate(R.layout.energy_widget, panel, false)
        val heightDp = AppWidgetManager.getInstance(this).getAppWidgetOptions(id)
            .getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 54).coerceAtLeast(40)
        panel.addView(preview, LinearLayout.LayoutParams(-1, (heightDp * resources.displayMetrics.density).toInt()))
        val scorePreview = preview.findViewById<TextView>(R.id.energy_score)
        val gradePreview = preview.findViewById<TextView>(R.id.energy_grade)
        val hintPreview = preview.findViewById<TextView>(R.id.energy_hint)
        val advicePreview = preview.findViewById<TextView>(R.id.energy_advice)
        advicePreview.text = getString(R.string.energy_advice_example)
        val divider = preview.findViewById<ImageView>(R.id.energy_divider)
        divider.visibility = android.view.View.VISIBLE
        hintPreview.maxLines = 1
        scorePreview.text = "78"
        gradePreview.text = "B"
        gradePreview.contentDescription = getString(R.string.energy_grade, "B")
        hintPreview.setText(R.string.energy_hint_example)
        fun field(label: Int, initial: String, viewId: Int, numeric: Boolean = false): EditText {
            val title = TextView(this).apply { setText(label); setPadding(0,padding,0,0) }
            val value = EditText(this).apply {
                this.id = viewId
                setSingleLine()
                if (numeric) inputType = InputType.TYPE_CLASS_NUMBER
                setText(initial)
                setSelectAllOnFocus(true)
            }
            title.labelFor = value.id
            panel.addView(title)
            panel.addView(value)
            return value
        }
        fun colorField(label: Int, key: String, default: Int, viewId: Int): EditText {
            val input = field(label, hex(settings.getInt(key, default)), viewId)
            val shortcuts = LinearLayout(this)
            panel.addView(shortcuts)
            for ((caption, selected) in listOf(
                R.string.energy_white to Color.WHITE, R.string.energy_black to Color.BLACK,
                R.string.energy_pick to null
            )) {
                shortcuts.addView(Button(this).apply {
                    setText(caption)
                    setOnClickListener {
                        if (selected != null) input.setText(hex(selected))
                        else pickColor(color(input) ?: default) { input.setText(hex(it)) }
                    }
                }, LinearLayout.LayoutParams(0, -2, 1f))
            }
            return input
        }
        val scoreSize = field(R.string.energy_score_size, settings.getInt("scoreSize",36).toString(), R.id.energy_edit_score_size,true)
        val gradeSize = field(R.string.energy_grade_size, EnergyWidget.letterSize(settings).toString(), R.id.energy_edit_grade_size,true)
        val hintSize = field(R.string.energy_hint_size, settings.getInt("hintSize",15).toString(), R.id.energy_edit_hint_size,true)
        val textColor = colorField(R.string.energy_text_color, "text", EnergyWidget.defaultText, R.id.energy_edit_text_color)
        val backgroundColor = colorField(R.string.energy_bg_color, "background", EnergyWidget.defaultBackground, R.id.energy_edit_background_color)
        val opacityText = TextView(this)
        val opacity = SeekBar(this).apply { this.id = R.id.energy_edit_opacity; max = 100; progress = settings.getInt("opacity",100) }
        panel.addView(opacityText)
        panel.addView(opacity)
        fun refresh() {
            opacityText.text = "${getString(R.string.energy_opacity)}  ${opacity.progress}%"
            opacity.contentDescription = opacityText.text
            val fg = color(textColor) ?: EnergyWidget.defaultText
            gradePreview.setTextColor(EnergyWidget.letterColor("B", fg, color(backgroundColor) ?: EnergyWidget.defaultBackground, opacity.progress))
            divider.setBackgroundColor((fg and 0xffffff) or 0x48000000)
            // Stand in for the wallpaper while previewing a transparent widget.
            preview.setBackgroundColor(if (Color.luminance(fg) > 0.18) Color.rgb(28, 30, 40) else Color.WHITE)
            for ((sample, input) in listOf(scorePreview to scoreSize, gradePreview to gradeSize, hintPreview to hintSize, advicePreview to hintSize)) {
                if (sample != gradePreview) sample.setTextColor(fg)
                size(input)?.let { sample.textSize = it.toFloat() }
            }
            advicePreview.visibility = if (EnergyWidget.fitsTwoLines(this, size(hintSize) ?: 15, heightDp))
                android.view.View.VISIBLE else android.view.View.GONE
            preview.findViewById<ImageView>(R.id.energy_background).apply {
                setColorFilter(color(backgroundColor) ?: EnergyWidget.defaultBackground)
                imageAlpha = opacity.progress * 255 / 100
            }
        }
        val watcher = object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
            override fun afterTextChanged(s: Editable?) = refresh()
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
        }
        for (input in listOf(scoreSize, gradeSize, hintSize, textColor, backgroundColor)) input.addTextChangedListener(watcher)
        opacity.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(s: SeekBar, v: Int, user: Boolean) = refresh()
            override fun onStartTrackingTouch(s: SeekBar) {}
            override fun onStopTrackingTouch(s: SeekBar) {}
        })
        refresh()
        panel.addView(Button(this).apply {
            setText(R.string.energy_save)
            setOnClickListener {
                val fg = color(textColor)
                val bg = color(backgroundColor)
                if (fg == null || bg == null) {
                    (if (fg == null) textColor else backgroundColor).error = getString(R.string.energy_bad_color)
                    return@setOnClickListener
                }
                val editor = settings.edit()
                for ((key, input) in listOf("scoreSize" to scoreSize, "gradeSize" to gradeSize, "hintSize" to hintSize)) {
                    val sp = size(input)
                    if (sp == null) {
                        input.error = getString(R.string.energy_bad_size, EnergyWidget.sizeRange.first, EnergyWidget.sizeRange.last)
                        input.requestFocus()
                        return@setOnClickListener
                    }
                    editor.putInt(key, sp)
                }
                editor.putBoolean("compactLetter",true).putInt("text",fg).putInt("background",bg).putInt("opacity",opacity.progress).apply()
                EnergyWidget.render(this@EnergyWidgetSettings)
                setResult(RESULT_OK, reply)
                finish()
            }
        })
    }

    private fun size(input: EditText) = input.text.toString().toIntOrNull()?.takeIf { it in EnergyWidget.sizeRange }

    private fun hex(value: Int) = String.format(Locale.ROOT, "#%06X", value and 0xffffff)

    private fun color(input: EditText): Int? {
        val value = input.text.toString().trim()
        return if (value.matches(Regex("#[a-fA-F0-9]{6}"))) Color.parseColor(value) else null
    }

    private fun pickColor(initial: Int, selected: (Int) -> Unit) {
        val padding = (16 * resources.displayMetrics.density).toInt()
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding, padding, padding, 0)
        }
        val swatch = TextView(this).apply { gravity = Gravity.CENTER; setPadding(0,padding,0,padding) }
        panel.addView(swatch)
        val channels = listOf(R.string.energy_red to Color.red(initial),
            R.string.energy_green to Color.green(initial), R.string.energy_blue to Color.blue(initial)).map { (label, value) ->
            panel.addView(TextView(this).apply { setText(label) })
            SeekBar(this).apply { max = 255; progress = value; contentDescription = getString(label); panel.addView(this) }
        }
        fun current() = Color.rgb(channels[0].progress, channels[1].progress, channels[2].progress)
        fun update() {
            val value = current()
            swatch.text = hex(value)
            swatch.setBackgroundColor(value)
            swatch.setTextColor(if (Color.luminance(value) > 0.18) Color.BLACK else Color.WHITE)
        }
        val listener = object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(bar: SeekBar?, progress: Int, fromUser: Boolean) = update()
            override fun onStartTrackingTouch(bar: SeekBar?) {}
            override fun onStopTrackingTouch(bar: SeekBar?) {}
        }
        channels.forEach { it.setOnSeekBarChangeListener(listener) }
        val palette = LinearLayout(this)
        panel.addView(palette)
        for (value in listOf(0xffcc4848,0xffdc8526,0xffe0c54c,0xff358565,0xff387cc2,0xff8a60ad)) {
            val rgb = value.toInt()
            palette.addView(Button(this).apply {
                backgroundTintList = ColorStateList.valueOf(rgb)
                contentDescription = hex(rgb)
                setOnClickListener {
                    channels[0].progress = Color.red(rgb)
                    channels[1].progress = Color.green(rgb)
                    channels[2].progress = Color.blue(rgb)
                }
            }, LinearLayout.LayoutParams(0,-2,1f))
        }
        update()
        AlertDialog.Builder(this).setTitle(R.string.energy_pick)
            .setView(ScrollView(this).apply { addView(panel) })
            .setNegativeButton(android.R.string.cancel,null)
            .setPositiveButton(android.R.string.ok) { _, _ -> selected(current()) }.show()
    }
}
