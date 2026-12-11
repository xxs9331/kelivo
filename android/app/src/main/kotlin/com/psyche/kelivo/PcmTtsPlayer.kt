package com.psyche.kelivo

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.PlaybackParams
import android.os.Handler
import android.os.Build
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** One streaming track per reply, including Bluetooth output and paragraph boundaries. */
class PcmTtsPlayer(context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "app.tts_pcm")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val runtime = (context.applicationContext as KelivoApplication).backgroundRuntime
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private val callAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    @Volatile private var inCall = false
    private var previousMode = AudioManager.MODE_NORMAL
    private var previousSpeaker = false
    private var previousDevice: AudioDeviceInfo? = null
    private var routeGeneration = 0
    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (inCall && change == AudioManager.AUDIOFOCUS_LOSS) channel.invokeMethod("callInterrupted", null)
        else if (!inCall && change < 0 && current != null) channel.invokeMethod("interrupted", null)
    }
    private val focusRequest = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT).setAudioAttributes(attributes).setOnAudioFocusChangeListener(focusListener, main).build()
    } else null
    private val callFocusRequest = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT).setAudioAttributes(callAttributes).setOnAudioFocusChangeListener(focusListener, main).build()
    } else null
    @Volatile private var current: Session? = null
    @Volatile private var generation = 0

    private class Session(val id: Int, val generation: Int, val rate: Int, val track: AudioTrack) {
        var writtenFrames = 0L
        @Volatile var paused = false
    }

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "voiceConversation" -> setVoiceConversation(call.argument<Boolean>("enabled") == true, result)
                    "voiceConversationBackground" -> {
                        check(inCall) { "No active voice conversation" }
                        runtime.startVoiceConversation(result)
                    }
                    "start" -> {
                        stop()
                        val token = generation
                        val id = requireNotNull(call.argument<Int>("session"))
                        val rate = requireNotNull(call.argument<Int>("sampleRate"))
                        val speed = requireNotNull(call.argument<Number>("speed")).toFloat()
                        require(rate == 24000 && speed in 0.8f..2.0f)
                        async(result) {
                            val minimum = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
                            require(minimum > 0)
                            val track = AudioTrack.Builder()
                                .setAudioAttributes(if (inCall) callAttributes else attributes)
                                .setAudioFormat(AudioFormat.Builder().setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                                .setTransferMode(AudioTrack.MODE_STREAM)
                                .setBufferSizeInBytes(maxOf(minimum * 2, rate / 2))
                                .build()
                            synchronized(this) {
                                if (generation != token) { track.release(); return@async }
                                try { requestFocus() } catch (error: Exception) { track.release(); throw error }
                                current = Session(id, token, rate, track)
                                track.playbackParams = PlaybackParams().setSpeed(speed)
                                track.play()
                            }
                        }
                    }
                    "write" -> {
                        val id = requireNotNull(call.argument<Int>("session"))
                        val bytes = requireNotNull(call.argument<ByteArray>("bytes"))
                        require(bytes.size % 2 == 0 && bytes.size <= 1024 * 1024)
                        async(result) {
                            val session = current ?: return@async
                            if (session.id != id || session.generation != generation) return@async
                            var offset = 0
                            while (offset < bytes.size && current === session) {
                                val written = session.track.write(bytes, offset, bytes.size - offset, AudioTrack.WRITE_BLOCKING)
                                if (current !== session) return@async
                                check(written > 0) { "PCM output write failed" }
                                offset += written
                                session.writtenFrames += written / 2
                            }
                        }
                    }
                    "finish" -> {
                        val id = requireNotNull(call.argument<Int>("session"))
                        async(result) {
                            val session = current ?: return@async
                            if (session.id != id || session.generation != generation) return@async
                            var deadline = SystemClock.elapsedRealtime() + 10000
                            while (current === session && frames(session) < session.writtenFrames) {
                                if (session.paused) deadline = SystemClock.elapsedRealtime() + 10000
                                check(SystemClock.elapsedRealtime() < deadline) { "PCM output drain timed out" }
                                Thread.sleep(20)
                            }
                        }
                    }
                    "position" -> result.success(current?.let { (frames(it) * 1000 / it.rate).toInt() } ?: 0)
                    "pause" -> { current?.let { it.paused = true; it.track.pause() }; result.success(null) }
                    "resume" -> { current?.let { requestFocus(); it.track.play(); it.paused = false }; result.success(null) }
                    "speed" -> {
                        val speed = requireNotNull(call.argument<Number>("speed")).toFloat()
                        require(speed in 0.8f..2.0f)
                        current?.track?.playbackParams = PlaybackParams().setSpeed(speed)
                        result.success(null)
                    }
                    "stop" -> { stop(); result.success(null) }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("pcm_playback_error", "PCM playback operation failed", null)
            }
        }
    }

    private fun frames(session: Session) = session.track.playbackHeadPosition.toLong() and 0xffffffffL

    @Suppress("DEPRECATION")
    private fun requestFocus() {
        val result = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            audioManager.requestAudioFocus(requireNotNull(if (inCall) callFocusRequest else focusRequest))
        } else audioManager.requestAudioFocus(focusListener, if (inCall) AudioManager.STREAM_VOICE_CALL else AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        check(result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) { "Audio focus unavailable" }
    }

    private fun async(result: MethodChannel.Result, work: () -> Unit) {
        worker.execute {
            try {
                work()
                main.post { result.success(null) }
            } catch (_: Exception) {
                main.post { result.error("pcm_playback_error", "PCM playback operation failed", null) }
            }
        }
    }

    @Synchronized private fun stop() {
        generation++
        val session = current
        current = null
        if (session != null) {
            try { session.track.pause(); session.track.flush(); session.track.stop() } catch (_: Exception) { }
            // Stop sound immediately, but free native audio only after the
            // worker has left any blocking write or playback-position read.
            worker.execute { try { session.track.release() } catch (_: Exception) { } }
        }
        if (!inCall) abandonFocus()
    }

    @Suppress("DEPRECATION")
    private fun abandonFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            audioManager.abandonAudioFocusRequest(requireNotNull(focusRequest))
            audioManager.abandonAudioFocusRequest(requireNotNull(callFocusRequest))
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(focusListener)
        }
    }

    @Suppress("DEPRECATION")
    private fun endCall() {
        runtime.endVoiceConversation()
        if (!inCall) return
        stop()
        inCall = false
        routeGeneration++
        abandonFocus()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audioManager.clearCommunicationDevice()
            previousDevice?.let { audioManager.setCommunicationDevice(it) }
            previousDevice = null
        } else {
            audioManager.stopBluetoothSco()
            audioManager.isBluetoothScoOn = false
            audioManager.isSpeakerphoneOn = previousSpeaker
        }
        audioManager.mode = previousMode
    }

    @Suppress("DEPRECATION")
    private fun setVoiceConversation(enabled: Boolean, result: MethodChannel.Result) {
        if (!enabled) { endCall(); result.success(null); return }
        if (inCall) { result.success(null); return }
        stop()
        previousMode = audioManager.mode
        previousSpeaker = audioManager.isSpeakerphoneOn
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) previousDevice = audioManager.communicationDevice
        inCall = true
        val token = ++routeGeneration
        try {
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            requestFocus()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val devices = audioManager.availableCommunicationDevices
                val preference = listOf(AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                    AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
                val device = preference.firstNotNullOfOrNull { type -> devices.firstOrNull { it.type == type } }
                if (device != null) {
                    check(audioManager.setCommunicationDevice(device)) { "Call audio route unavailable" }
                    val deadline = SystemClock.elapsedRealtime() + 5000
                    main.post(object : Runnable {
                        override fun run() {
                            try {
                                if (token != routeGeneration || !inCall) {
                                    result.error("call_cancelled", "Voice conversation was cancelled", null)
                                } else if (audioManager.communicationDevice?.id == device.id) result.success(null)
                                else if (SystemClock.elapsedRealtime() >= deadline) {
                                    endCall()
                                    result.error("call_route_error", "Bluetooth call audio did not become ready", null)
                                } else main.postDelayed(this, 100)
                            } catch (_: Exception) {
                                endCall()
                                result.error("call_route_error", "Call audio route unavailable", null)
                            }
                        }
                    })
                    return
                }
            } else {
                val headset = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
                if (headset) { audioManager.startBluetoothSco(); audioManager.isBluetoothScoOn = true }
                else audioManager.isSpeakerphoneOn = !audioManager.isWiredHeadsetOn
            }
            result.success(null)
        } catch (error: Exception) {
            endCall()
            throw error
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        endCall()
        stop()
        worker.shutdown()
    }

    fun interruptCall() {
        endCall()
        channel.invokeMethod("callInterrupted", null)
    }
}
