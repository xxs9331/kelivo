package com.psyche.kelivo

import android.media.AudioTrack
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], application = KelivoApplication::class)
class PcmTtsPlayerTest {
    private class Messenger : BinaryMessenger {
        lateinit var handler: BinaryMessenger.BinaryMessageHandler
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler != null) this.handler = handler
        }
        override fun send(channel: String, message: ByteBuffer?) = Unit
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
        fun call(method: String, args: Any? = null, reply: () -> Unit = {}) {
            val data = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
            data.flip()
            handler.onMessage(data) { response ->
                response?.flip()
                response?.let { StandardMethodCodec.INSTANCE.decodeEnvelope(it) }
                reply()
            }
        }
    }

    @Test fun stoppingMutesImmediatelyButReleasesOnlyAfterTheAudioWorkerFinishes() {
        val messenger = Messenger()
        val player = PcmTtsPlayer(RuntimeEnvironment.getApplication(), messenger)
        val worker = ReflectionHelpers.getField<ExecutorService>(player, "worker")
        val unblock = CountDownLatch(1)
        try {
            var started = false
            messenger.call("start", mapOf("session" to 1, "sampleRate" to 24000, "speed" to 1.0)) { started = true }
            worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertTrue(started)
            val session = ReflectionHelpers.getField<Any>(player, "current")
            val track = ReflectionHelpers.getField<AudioTrack>(session, "track")
            assertEquals(AudioTrack.PLAYSTATE_PLAYING, track.playState)
            val busy = CountDownLatch(1)
            worker.execute { busy.countDown(); check(unblock.await(5, TimeUnit.SECONDS)) }
            assertTrue(busy.await(5, TimeUnit.SECONDS))
            var stopped = false
            messenger.call("stop") { stopped = true }
            assertTrue(stopped)
            assertNull(ReflectionHelpers.getField<Any?>(player, "current"))
            assertEquals(AudioTrack.PLAYSTATE_STOPPED, track.playState)
            assertEquals(AudioTrack.STATE_INITIALIZED, track.state)
            unblock.countDown()
            worker.submit {}.get(5, TimeUnit.SECONDS)
            assertEquals(AudioTrack.STATE_UNINITIALIZED, track.state)
            // A fresh reply still starts after the previous track was released.
            messenger.call("start", mapOf("session" to 2, "sampleRate" to 24000, "speed" to 1.0))
            worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            val next = ReflectionHelpers.getField<Any>(player, "current")
            assertEquals(2, ReflectionHelpers.getField<Int>(next, "id").toInt())
        } finally {
            unblock.countDown()
            player.dispose()
            assertTrue(worker.awaitTermination(5, TimeUnit.SECONDS))
        }
    }
}
