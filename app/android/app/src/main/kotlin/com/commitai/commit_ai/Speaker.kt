package com.commitai.commit_ai

import android.content.Context
import android.media.AudioAttributes
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import java.util.Locale

/**
 * Spoken reminders ("Hi Dr. It's time to call Stella back."), in the most natural English voice
 * the phone has. On-device, so it works offline and costs nothing. Plays as an alarm sound, so
 * it is heard at alarm volume even when media volume is down.
 */
object Speaker {
    private var tts: TextToSpeech? = null
    private var ready = false
    private val waiting = mutableListOf<() -> Unit>()
    private val main = Handler(Looper.getMainLooper())
    private var finish: ((Boolean) -> Unit)? = null

    // Google's natural-sounding female voices (the closest to Siri's default), best first.
    private val liked = listOf("tpf", "sfg", "iob", "tpc", "iog")
    private val countries = listOf("US", "GB", "NG", "AU", "CA")

    fun speak(ctx: Context, text: String, done: (Boolean) -> Unit) {
        stop()
        val once = object : (Boolean) -> Unit {
            var called = false
            override fun invoke(ok: Boolean) {
                if (called) return
                called = true
                main.post { done(ok) }
            }
        }
        finish = once
        main.postDelayed({ once(false) }, 30_000) // never leave the caller waiting
        withTts(ctx) { t ->
            if (t == null) return@withTts once(false)
            val r = t.speak(text, TextToSpeech.QUEUE_FLUSH, Bundle(), "reminder-${System.nanoTime()}")
            if (r != TextToSpeech.SUCCESS) once(false)
        }
    }

    fun stop() {
        try {
            tts?.stop()
        } catch (_: Exception) {
        }
        finish?.invoke(false)
        finish = null
    }

    private fun withTts(ctx: Context, then: (TextToSpeech?) -> Unit) {
        val t = tts
        if (t != null && ready) return then(t)
        waiting.add { then(if (ready) tts else null) }
        if (t != null) return // still starting
        tts = TextToSpeech(ctx.applicationContext) { status ->
            main.post {
                val engine = tts
                if (status == TextToSpeech.SUCCESS && engine != null) {
                    setUp(engine)
                    ready = true
                } else {
                    tts = null
                }
                val run = waiting.toList()
                waiting.clear()
                run.forEach { it() }
            }
        }
    }

    private fun setUp(t: TextToSpeech) {
        t.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ALARM)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
        )
        t.setSpeechRate(0.95f)
        t.setPitch(1.0f)
        try {
            best(t)?.let { t.voice = it } ?: t.setLanguage(Locale.US)
        } catch (_: Exception) {
            t.setLanguage(Locale.US)
        }
        t.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(id: String?) {}
            override fun onDone(id: String?) {
                finish?.invoke(true)
                finish = null
            }

            @Deprecated("Deprecated in Java")
            override fun onError(id: String?) {
                finish?.invoke(false)
                finish = null
            }
        })
    }

    /** The best installed English voice that works offline. */
    private fun best(t: TextToSpeech): Voice? {
        val voices = (t.voices ?: return null).filter {
            it.locale.language == "en" && !it.isNetworkConnectionRequired &&
                !it.features.contains(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED)
        }
        return voices.sortedWith(
            compareByDescending<Voice> { it.quality }
                .thenBy { countries.indexOf(it.locale.country).let { i -> if (i < 0) 99 else i } }
                .thenBy { v -> liked.indexOfFirst { v.name.contains(it) }.let { i -> if (i < 0) 99 else i } }
        ).firstOrNull()
    }
}
