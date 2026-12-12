package dev.nathan.rex.data

import android.content.Context
import android.content.SharedPreferences
import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.DEFAULT_BOSUN_DEVICE
import dev.nathan.rex.model.DEFAULT_BOSUN_DIRECT_URL
import dev.nathan.rex.model.DEFAULT_BRIDGE_TAILNET_URL
import dev.nathan.rex.model.DEFAULT_DIRECT_REX_URL
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.ThemeId
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.model.VoiceMode

/**
 * Pure draft store abstraction so unit tests can verify full-UUIDv7 keying and zero auto-send
 * behavior without Android runtime dependencies.
 */
interface DraftStore {
    fun getDraft(blockId: String): String

    fun saveDraft(blockId: String, text: String)

    fun clearDraft(blockId: String)

    fun allDrafts(): Map<String, String>
}

class InMemoryDraftStore : DraftStore {
    private val map = LinkedHashMap<String, String>()

    override fun getDraft(blockId: String): String = map[blockId].orEmpty()

    override fun saveDraft(blockId: String, text: String) {
        if (text.isEmpty()) {
            map.remove(blockId)
        } else {
            map[blockId] = text
        }
    }

    override fun clearDraft(blockId: String) {
        map.remove(blockId)
    }

    override fun allDrafts(): Map<String, String> = map.toMap()
}

/**
 * SharedPreferences store for host config, theme, collapsed sections, local Direct-mode metadata,
 * voice settings, and unsent per-block composer drafts keyed by FULL UUIDv7 blockId.
 *
 * Unsent drafts are persisted purely for user editing continuity and MUST NEVER be auto-sent on
 * reconnect (Invariant 3).
 */
class RexPreferences(context: Context) : DraftStore {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var themeId: ThemeId
        get() = ThemeId.fromId(prefs.getString(KEY_THEME, ThemeId.CHARCOAL.id))
        set(value) {
            prefs.edit().putString(KEY_THEME, value.id).apply()
        }

    var transportMode: TransportMode
        get() = TransportMode.fromId(prefs.getString(KEY_TRANSPORT_MODE, TransportMode.BRIDGE.id))
        set(value) {
            prefs.edit().putString(KEY_TRANSPORT_MODE, value.id).apply()
        }

    var bridgeUrl: String
        get() =
            prefs.getString(KEY_BRIDGE_URL, DEFAULT_BRIDGE_TAILNET_URL)?.takeIf { it.isNotBlank() }
                ?: DEFAULT_BRIDGE_TAILNET_URL
        set(value) {
            prefs.edit().putString(KEY_BRIDGE_URL, value.trim().trimEnd('/')).apply()
        }

    var directRexUrl: String
        get() =
            prefs.getString(KEY_DIRECT_REX_URL, DEFAULT_DIRECT_REX_URL)?.takeIf { it.isNotBlank() }
                ?: DEFAULT_DIRECT_REX_URL
        set(value) {
            prefs.edit().putString(KEY_DIRECT_REX_URL, value.trim().trimEnd('/')).apply()
        }

    var bosunDirectUrl: String
        get() =
            prefs.getString(KEY_BOSUN_DIRECT_URL, DEFAULT_BOSUN_DIRECT_URL)?.takeIf {
                it.isNotBlank()
            } ?: DEFAULT_BOSUN_DIRECT_URL
        set(value) {
            prefs.edit().putString(KEY_BOSUN_DIRECT_URL, value.trim().trimEnd('/')).apply()
        }

    var bosunDeviceId: String
        get() =
            prefs.getString(KEY_BOSUN_DEVICE, DEFAULT_BOSUN_DEVICE)?.takeIf { it.isNotBlank() }
                ?: DEFAULT_BOSUN_DEVICE
        set(value) {
            prefs.edit().putString(KEY_BOSUN_DEVICE, value.trim()).apply()
        }

    var pushToTalkDefault: Boolean
        get() = prefs.getBoolean(KEY_PTT_DEFAULT, false)
        set(value) {
            prefs.edit().putBoolean(KEY_PTT_DEFAULT, value).apply()
        }

    /** Hold a bridge socket in the background and notify for each waiting prompt. */
    var promptWatchEnabled: Boolean
        get() = prefs.getBoolean(KEY_PROMPT_WATCH, true)
        set(value) {
            prefs.edit().putBoolean(KEY_PROMPT_WATCH, value).apply()
        }

    /** Ask Android 16 for a status-bar chip with how many agents are waiting or busy. */
    var liveChipEnabled: Boolean
        get() = prefs.getBoolean(KEY_LIVE_CHIP, true)
        set(value) {
            prefs.edit().putBoolean(KEY_LIVE_CHIP, value).apply()
        }

    var defaultVoiceMode: VoiceMode
        get() = VoiceMode.fromWire(prefs.getString(KEY_VOICE_MODE, VoiceMode.OPERATOR.wire))
        set(value) {
            prefs.edit().putString(KEY_VOICE_MODE, value.wire).apply()
        }

    var terminalFontSp: Float
        get() = prefs.getFloat(KEY_TERM_FONT_SP, 12.5f).coerceIn(8f, 22f)
        set(value) {
            prefs.edit().putFloat(KEY_TERM_FONT_SP, value.coerceIn(8f, 22f)).apply()
        }

    var terminalWrapLines: Boolean
        get() = prefs.getBoolean(KEY_TERM_WRAP, true)
        set(value) {
            prefs.edit().putBoolean(KEY_TERM_WRAP, value).apply()
        }

    var quickKeysExpanded: Boolean
        get() = prefs.getBoolean(KEY_QUICK_KEYS_EXPANDED, true)
        set(value) {
            prefs.edit().putBoolean(KEY_QUICK_KEYS_EXPANDED, value).apply()
        }

    /** Sessions open on the Terminal tab; off, one with a transcript opens on Stream. */
    var openOnTerminal: Boolean
        get() = prefs.getBoolean(KEY_OPEN_ON_TERMINAL, true)
        set(value) {
            prefs.edit().putBoolean(KEY_OPEN_ON_TERMINAL, value).apply()
        }

    /** The Terminal tab's keyboard types into the terminal; off brings the message box back. */
    var terminalDirectTyping: Boolean
        get() = prefs.getBoolean(KEY_TERM_DIRECT_TYPING, true)
        set(value) {
            prefs.edit().putBoolean(KEY_TERM_DIRECT_TYPING, value).apply()
        }

    /** Word suggestions, glide and voice typing on the terminal's keyboard; off sends raw keys. */
    var terminalKeyboardSuggestions: Boolean
        get() = prefs.getBoolean(KEY_TERM_KEYBOARD_SUGGESTIONS, true)
        set(value) {
            prefs.edit().putBoolean(KEY_TERM_KEYBOARD_SUGGESTIONS, value).apply()
        }

    /** Raising the terminal's keyboard takes the session and fits it to the phone until leaving. */
    var terminalAutoFit: Boolean
        get() = prefs.getBoolean(KEY_TERM_AUTO_FIT, true)
        set(value) {
            prefs.edit().putBoolean(KEY_TERM_AUTO_FIT, value).apply()
        }

    fun getCollapsedSections(): Set<String> =
        prefs.getStringSet(KEY_COLLAPSED_SECTIONS, emptySet()).orEmpty().toSet()

    fun setCollapsedSections(keys: Set<String>) {
        prefs.edit().putStringSet(KEY_COLLAPSED_SECTIONS, keys.toSet()).apply()
    }

    override fun getDraft(blockId: String): String =
        prefs.getString(draftKey(blockId), "").orEmpty()

    override fun saveDraft(blockId: String, text: String) {
        val editor = prefs.edit()
        if (text.isEmpty()) {
            editor.remove(draftKey(blockId))
        } else {
            editor.putString(draftKey(blockId), text)
        }
        editor.apply()
    }

    override fun clearDraft(blockId: String) {
        prefs.edit().remove(draftKey(blockId)).apply()
    }

    override fun allDrafts(): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for ((k, v) in prefs.all) {
            if (k.startsWith(DRAFT_PREFIX) && v is String && v.isNotEmpty()) {
                out[k.removePrefix(DRAFT_PREFIX)] = v
            }
        }
        return out
    }

    fun getLocalBlockMeta(blockId: String): BlockMeta {
        val raw = prefs.getString(metaKey(blockId), null) ?: return BlockMeta()
        return runCatching { RexJson.decodeFromString<BlockMeta>(raw) }.getOrDefault(BlockMeta())
    }

    fun saveLocalBlockMeta(blockId: String, meta: BlockMeta) {
        prefs.edit().putString(metaKey(blockId), RexJson.encodeToString(meta)).apply()
    }

    private fun draftKey(blockId: String): String = "$DRAFT_PREFIX$blockId"

    private fun metaKey(blockId: String): String = "$META_PREFIX$blockId"

    private companion object {
        const val PREFS_NAME = "rex_app_prefs_v1"
        const val KEY_THEME = "theme_id"
        const val KEY_TRANSPORT_MODE = "transport_mode"
        const val KEY_BRIDGE_URL = "bridge_url"
        const val KEY_DIRECT_REX_URL = "direct_rex_url"
        const val KEY_BOSUN_DIRECT_URL = "bosun_direct_url"
        const val KEY_BOSUN_DEVICE = "bosun_device_id"
        const val KEY_PTT_DEFAULT = "ptt_default"
        const val KEY_VOICE_MODE = "voice_mode"
        const val KEY_PROMPT_WATCH = "prompt_watch_enabled"
        const val KEY_LIVE_CHIP = "live_chip_enabled"
        const val KEY_TERM_FONT_SP = "term_font_sp"
        const val KEY_TERM_WRAP = "term_wrap"
        const val KEY_QUICK_KEYS_EXPANDED = "quick_keys_expanded"
        const val KEY_OPEN_ON_TERMINAL = "open_on_terminal"
        const val KEY_TERM_DIRECT_TYPING = "terminal_direct_typing"
        const val KEY_TERM_KEYBOARD_SUGGESTIONS = "terminal_keyboard_suggestions"
        const val KEY_TERM_AUTO_FIT = "terminal_auto_fit"
        const val KEY_COLLAPSED_SECTIONS = "collapsed_sections"
        const val DRAFT_PREFIX = "draft:"
        const val META_PREFIX = "meta:"
    }
}
