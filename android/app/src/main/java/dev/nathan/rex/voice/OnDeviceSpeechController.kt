package dev.nathan.rex.voice

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Mode A on-device dictation ([SpeechRecognizer]) and Read-Last-Turn-Aloud ([TextToSpeech]).
 *
 * Works completely offline / in Direct Rex mode with zero server voice cost. Recognized dictation
 * text is always delivered to the composer at the caret UNSENT so the user verifies before sending.
 */
class OnDeviceSpeechController(private val context: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeakText: String? = null

    private val _isDictating = MutableStateFlow(false)
    val isDictating: StateFlow<Boolean> = _isDictating.asStateFlow()

    private val _isSpeakingTts = MutableStateFlow(false)
    val isSpeakingTts: StateFlow<Boolean> = _isSpeakingTts.asStateFlow()

    private val gemini = GeminiDictation(context.applicationContext)

    /** Which recognizer the next press will use, and why not Gemini when it is not. */
    val dictationEngineStatus: String
        get() =
            when (gemini.readiness) {
                GeminiDictation.Readiness.AVAILABLE -> "Gemini on-device (beta)"
                GeminiDictation.Readiness.DOWNLOADING -> "Standard · Gemini model downloading"
                else -> "Standard" + (gemini.lastProblem?.let { " · $it" } ?: "")
            }

    /** Looks for the Gemini speech model, downloading it when the phone can have it. */
    fun prepareDictation(onNote: (String) -> Unit) {
        mainHandler.post { gemini.prepare(onNote) }
    }

    fun startDictation(
        onPartial: (String) -> Unit,
        onFinalText: (String) -> Unit,
        onError: (String) -> Unit,
        onNote: (String) -> Unit = {},
    ) {
        mainHandler.post {
            stopDictationInternal()

            val geminiTookIt =
                gemini.start(
                    onActive = { active -> _isDictating.value = active },
                    onPartial = onPartial,
                    onFinalText = onFinalText,
                    onError = onError,
                    onNote = onNote,
                )

            if (geminiTookIt) {
                return@post
            }

            if (!SpeechRecognizer.isRecognitionAvailable(context)) {
                _isDictating.value = false
                onError("On-device speech recognition is unavailable on this device.")
                return@post
            }
            val sr = SpeechRecognizer.createSpeechRecognizer(context)
            recognizer = sr
            sr.setRecognitionListener(
                object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {
                        _isDictating.value = true
                    }

                    override fun onBeginningOfSpeech() = Unit

                    override fun onRmsChanged(rmsdB: Float) = Unit

                    override fun onBufferReceived(buffer: ByteArray?) = Unit

                    override fun onEndOfSpeech() {
                        _isDictating.value = false
                    }

                    override fun onError(error: Int) {
                        _isDictating.value = false
                        if (
                            error != SpeechRecognizer.ERROR_CLIENT &&
                                error != SpeechRecognizer.ERROR_NO_MATCH
                        ) {
                            onError("Dictation error ($error).")
                        }
                    }

                    override fun onResults(results: Bundle?) {
                        _isDictating.value = false
                        val best =
                            results
                                ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                                ?.firstOrNull()
                                ?.trim()
                                .orEmpty()
                        if (best.isNotEmpty()) {
                            onFinalText(best)
                        }
                    }

                    override fun onPartialResults(partialResults: Bundle?) {
                        val partial =
                            partialResults
                                ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                                ?.firstOrNull()
                                ?.trim()
                                .orEmpty()
                        if (partial.isNotEmpty()) {
                            onPartial(partial)
                        }
                    }

                    override fun onEvent(eventType: Int, params: Bundle?) = Unit
                },
            )

            val intent =
                Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(
                        RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                        RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
                    )
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault())
                }
            _isDictating.value = true
            runCatching { sr.startListening(intent) }
                .onFailure { err ->
                    _isDictating.value = false
                    onError(err.message ?: "Failed to start dictation.")
                }
        }
    }

    fun stopDictation() {
        mainHandler.post {
            gemini.stop()

            if (recognizer != null) {
                _isDictating.value = false
                runCatching { recognizer?.stopListening() }
            }
        }
    }

    private fun stopDictationInternal() {
        recognizer?.let {
            runCatching { it.cancel() }
            runCatching { it.destroy() }
        }
        recognizer = null
        _isDictating.value = false
    }

    fun speak(text: String) {
        val cleaned = stripMarkdownForSpeech(text).take(1_600)
        if (cleaned.isBlank()) return
        mainHandler.post {
            if (tts == null) {
                pendingSpeakText = cleaned
                tts =
                    TextToSpeech(context.applicationContext) { status ->
                        ttsReady = status == TextToSpeech.SUCCESS
                        if (ttsReady) {
                            tts?.language = Locale.getDefault()
                            tts?.setOnUtteranceProgressListener(
                                object : UtteranceProgressListener() {
                                    override fun onStart(utteranceId: String?) {
                                        _isSpeakingTts.value = true
                                    }

                                    override fun onDone(utteranceId: String?) {
                                        _isSpeakingTts.value = false
                                    }

                                    @Deprecated(
                                        message = "Deprecated in Android TextToSpeech API",
                                        replaceWith =
                                            ReplaceWith("onError(utteranceId, errorCode)"),
                                    )
                                    override fun onError(utteranceId: String?) {
                                        _isSpeakingTts.value = false
                                    }

                                    override fun onError(utteranceId: String?, errorCode: Int) {
                                        _isSpeakingTts.value = false
                                    }
                                },
                            )
                            pendingSpeakText?.let { queued ->
                                pendingSpeakText = null
                                speakNow(queued)
                            }
                        }
                    }
            } else if (ttsReady) {
                speakNow(cleaned)
            } else {
                pendingSpeakText = cleaned
            }
        }
    }

    private fun speakNow(text: String) {
        _isSpeakingTts.value = true
        tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "rex-turn-${System.currentTimeMillis()}")
    }

    fun stopSpeaking() {
        mainHandler.post {
            pendingSpeakText = null
            tts?.stop()
            _isSpeakingTts.value = false
        }
    }

    fun release() {
        mainHandler.post {
            stopDictationInternal()
            gemini.release()
            tts?.stop()
            tts?.shutdown()
            tts = null
            ttsReady = false
            _isSpeakingTts.value = false
        }
    }

    private fun stripMarkdownForSpeech(text: String): String =
        text
            .replace(Regex("```[\\s\\S]*?```"), " code block omitted. ")
            .replace(Regex("`([^`]+)`"), "$1")
            .replace(Regex("\\*\\*([^*]+)\\*\\*"), "$1")
            .replace(Regex("\\*([^*]+)\\*"), "$1")
            .replace(Regex("\\s+"), " ")
            .trim()
}
