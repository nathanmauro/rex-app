package dev.nathan.rex.voice

import android.content.Context
import android.util.Log
import com.google.common.util.concurrent.ListenableFuture
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.audio.AudioSource
import com.google.mlkit.genai.proofreading.Proofreader
import com.google.mlkit.genai.proofreading.ProofreaderOptions
import com.google.mlkit.genai.proofreading.Proofreading
import com.google.mlkit.genai.proofreading.ProofreadingRequest
import com.google.mlkit.genai.proofreading.ProofreadingSuggestion
import com.google.mlkit.genai.speechrecognition.SpeechRecognition
import com.google.mlkit.genai.speechrecognition.SpeechRecognizer
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerResponse
import com.google.mlkit.genai.speechrecognition.speechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.speechRecognizerRequest
import java.util.Locale
import java.util.concurrent.ExecutionException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Hold-to-dictate on the phone's own Gemini model: ML Kit GenAI speech recognition in advanced
 * mode, then ML Kit proofreading as the tidy-up pass.
 *
 * Prototype, 2026-12-11. Gboard's Rambler mode is much better than the system recognizer and has no
 * API, so an app cannot start it; this is the closest route that works without the keyboard. Both
 * libraries are beta and need AICore, so every failure falls back to the system recognizer for the
 * rest of the process.
 */
class GeminiDictation(private val context: Context) {
    enum class Readiness {
        UNKNOWN,
        AVAILABLE,
        DOWNLOADING,
        UNAVAILABLE,
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private var recognizer: SpeechRecognizer? = null
    private var proofreader: Proofreader? = null
    private var proofreaderReady = false
    private var listening: Job? = null

    var readiness: Readiness = Readiness.UNKNOWN
        private set

    /** Why the engine is not in use, for the Settings row; null while it is usable. */
    var lastProblem: String? = null
        private set

    /** Checks the model once and starts its download when the phone can have it. */
    fun prepare(onNote: (String) -> Unit) {
        if (readiness != Readiness.UNKNOWN) {
            return
        }

        readiness = Readiness.UNAVAILABLE

        scope.launch {
            runCatching { prepareRecognizer(onNote) }
                .onFailure { err -> giveUp("Gemini dictation is not available here", err) }

            runCatching { prepareProofreader() }
                .onFailure { err -> Log.w(TAG, "Proofreading unavailable", err) }
        }
    }

    private suspend fun prepareRecognizer(onNote: (String) -> Unit) {
        val options = speechRecognizerOptions {
            locale = Locale.getDefault()
            preferredMode = SpeechRecognizerOptions.Mode.MODE_ADVANCED
        }
        val client = SpeechRecognition.getClient(options)
        recognizer = client

        when (client.checkStatus()) {
            FeatureStatus.AVAILABLE -> markAvailable(client)

            FeatureStatus.DOWNLOADABLE,
            FeatureStatus.DOWNLOADING -> {
                readiness = Readiness.DOWNLOADING
                onNote("Downloading the on-device voice model…")
                awaitDownload(client, onNote)
            }

            else -> {
                lastProblem = "This phone does not offer Gemini speech recognition."
            }
        }
    }

    private suspend fun awaitDownload(client: SpeechRecognizer, onNote: (String) -> Unit) {
        client.download().collect { status ->
            when (status) {
                is DownloadStatus.DownloadCompleted -> {
                    markAvailable(client)
                    onNote("Gemini dictation is ready")
                }

                is DownloadStatus.DownloadFailed -> giveUp("Voice model download failed", status.e)

                else -> Unit
            }
        }
    }

    private suspend fun markAvailable(client: SpeechRecognizer) {
        readiness = Readiness.AVAILABLE
        lastProblem = null
        Log.i(TAG, "Gemini speech model is ready")

        // The first press should not pay for loading the model.
        runCatching { client.warmup() }
    }

    private suspend fun prepareProofreader() {
        // The proofreader covers a handful of languages; English is the only one wired up here.
        if (Locale.getDefault().language != Locale.ENGLISH.language) {
            return
        }

        val options =
            ProofreaderOptions.builder(context)
                .setInputType(ProofreaderOptions.InputType.VOICE)
                .setLanguage(ProofreaderOptions.Language.ENGLISH)
                .build()
        val client = Proofreading.getClient(options)
        proofreader = client

        if (client.checkFeatureStatus().await() == FeatureStatus.AVAILABLE) {
            proofreaderReady = true
            runCatching { client.prepareInferenceEngine().await() }
        }
    }

    /**
     * Starts listening. Returns false when this engine cannot take the press, so the caller falls
     * back to the system recognizer.
     */
    fun start(
        onActive: (Boolean) -> Unit,
        onPartial: (String) -> Unit,
        onFinalText: (String) -> Unit,
        onError: (String) -> Unit,
        onNote: (String) -> Unit,
    ): Boolean {
        val client = recognizer

        if (readiness != Readiness.AVAILABLE || client == null) {
            return false
        }

        listening?.cancel()

        val heard = Heard()
        val listen =
            scope.launch(start = CoroutineStart.LAZY) {
                try {
                    listen(client, heard, onPartial)
                } catch (err: CancellationException) {
                    throw err
                } catch (err: Exception) {
                    heard.failure = err
                }
            }

        listening = listen
        onActive(true)

        // Delivery outlives the listening job, so a press cut short still keeps what was heard.
        scope.launch {
            listen.join()

            if (listening === listen) {
                listening = null
                onActive(false)
            }

            heard.failure?.let { err ->
                giveUp("Gemini dictation failed", err)
                onError("Gemini dictation failed; the next press uses the standard recognizer.")
                return@launch
            }

            val text = heard.text

            if (text.isBlank()) {
                return@launch
            }

            val tidied = tidy(text)
            trace { "heard <$text> tidied <$tidied>" }
            Log.i(TAG, "Press ended: ${text.length} chars heard, tidied=${tidied != null}")
            onFinalText(tidied ?: text)
            onNote(if (tidied != null) "Dictated with Gemini, tidied" else "Dictated with Gemini")
        }

        listen.start()

        return true
    }

    private suspend fun listen(
        client: SpeechRecognizer,
        heard: Heard,
        onPartial: (String) -> Unit,
    ) {
        val request = speechRecognizerRequest { audioSource = AudioSource.fromMic() }

        client.startRecognition(request).collect { response ->
            when (response) {
                is SpeechRecognizerResponse.PartialTextResponse -> {
                    trace { "partial <${response.text}>" }
                    heard.onPartial(response.text)
                    onPartial(heard.text)
                }

                is SpeechRecognizerResponse.FinalTextResponse -> {
                    trace { "final <${response.text}>" }
                    heard.onFinal(response.text)
                    onPartial(heard.text)
                }

                is SpeechRecognizerResponse.ErrorResponse -> heard.failure = response.e

                else -> Unit
            }
        }
    }

    /** Ends the press. The flow then delivers its last text and completes. */
    fun stop() {
        val client = recognizer ?: return
        val listen = listening ?: return

        scope.launch {
            runCatching { client.stopRecognition() }

            // A recognizer that never completes must not leave the mic looking live.
            delay(STOP_GRACE_MS)

            if (listen.isActive) {
                listen.cancel()
            }
        }
    }

    fun release() {
        scope.cancel()
        runCatching { recognizer?.close() }
        runCatching { proofreader?.close() }
    }

    /** What one press has produced so far. */
    /** What one press has heard so far: the settled segments and the one still being spoken. */
    internal class Heard {
        var transcript = ""
            private set

        var partial = ""
            private set

        var failure: Exception? = null

        /** Everything heard, the unsettled tail included, so a release mid-word loses nothing. */
        val text: String
            get() = joinSegments(transcript, partial)

        fun onPartial(segmentSoFar: String) {
            partial = segmentSoFar
        }

        fun onFinal(segment: String) {
            transcript = joinSegments(transcript, segment)
            partial = ""
        }
    }

    /** The proofread text, or null when the pass did not run or changed nothing. */
    private suspend fun tidy(text: String): String? {
        val client = proofreader

        if (!proofreaderReady || client == null || text.length > PROOFREAD_MAX_CHARS) {
            return null
        }

        val suggestion =
            withTimeoutOrNull(PROOFREAD_TIMEOUT_MS) {
                runCatching {
                    val request = ProofreadingRequest.builder(text).build()
                    val result = client.runInference(request).await()
                    val suggestions: List<ProofreadingSuggestion> = result.results

                    suggestions.firstOrNull()?.text?.trim()
                }
                    .onFailure { err -> Log.w(TAG, "Proofreading failed", err) }
                    .getOrNull()
            }

        return suggestion?.takeIf { it.isNotBlank() && it != text }
    }

    /**
     * Logs what was heard, which stays out of the log unless asked for: `adb shell setprop
     * log.tag.RexGeminiDictation VERBOSE`.
     */
    private inline fun trace(message: () -> String) {
        if (Log.isLoggable(TAG, Log.VERBOSE)) {
            Log.v(TAG, message())
        }
    }

    private fun giveUp(problem: String, err: Throwable?) {
        Log.w(TAG, problem, err)
        readiness = Readiness.UNAVAILABLE
        lastProblem = if (err?.message.isNullOrBlank()) problem else "$problem: ${err?.message}"
    }

    companion object {
        private const val TAG = "RexGeminiDictation"
        private const val STOP_GRACE_MS = 4_000L
        private const val PROOFREAD_TIMEOUT_MS = 4_000L

        // The proofreader takes under 256 tokens; longer dictation goes in as heard.
        private const val PROOFREAD_MAX_CHARS = 800

        /**
         * Adds a segment to the transcript. Measured on a Pixel 10 (2026-12-11, replayed in
         * GeminiDictationTest): a final is one new segment, never the utterance so far, and a
         * partial is only the segment still being spoken.
         */
        internal fun joinSegments(transcript: String, segment: String): String {
            val next = segment.trim()

            return when {
                transcript.isEmpty() -> next
                next.isEmpty() -> transcript
                else -> "$transcript $next"
            }
        }
    }
}

private suspend fun <T> ListenableFuture<T>.await(): T = suspendCancellableCoroutine { cont ->
    addListener(
        {
            try {
                cont.resume(get())
            } catch (err: ExecutionException) {
                cont.resumeWithException(err.cause ?: err)
            } catch (err: Exception) {
                cont.resumeWithException(err)
            }
        },
        { runnable -> runnable.run() },
    )

    cont.invokeOnCancellation { cancel(true) }
}
