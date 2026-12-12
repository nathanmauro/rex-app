package dev.nathan.rex.state

import android.content.Intent
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.PulseFilter
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SettingsSection
import dev.nathan.rex.model.ThemeId
import dev.nathan.rex.model.VoiceMode
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets

/**
 * Parsed result from either a `rexapp://` deep-link URI or `rex_*` Android Intent extras
 * (`docs/design-tokens.md` Section 5).
 *
 * SAFETY: Opening `rexapp://voice` or passing `rex_voice_sheet=open` ONLY displays the Voice Sheet
 * UI — it NEVER sets any flag that auto-starts LiveKit or claims `bosun.active`.
 */
data class LaunchCommand(
    val route: String? = null,
    val blockId: String? = null,
    val tab: DetailTab? = null,
    val filter: PulseFilter? = null,
    val agents: Set<AgentKind>? = null,
    val sessionId: String? = null,
    val query: String? = null,
    val searchScope: SearchScope? = null,
    val themeId: ThemeId? = null,
    val bridgeUrl: String? = null,
    val demoMode: Boolean? = null,
    val voiceSheetOpen: Boolean? = null,
    val voiceMode: VoiceMode? = null,
    val settingsSection: SettingsSection? = null,
) {
    val isEmpty: Boolean
        get() =
            route == null &&
                blockId == null &&
                tab == null &&
                filter == null &&
                agents == null &&
                sessionId == null &&
                query == null &&
                searchScope == null &&
                themeId == null &&
                bridgeUrl == null &&
                demoMode == null &&
                voiceSheetOpen == null &&
                voiceMode == null &&
                settingsSection == null
}

object DeepLinkRouter {
    fun fromIntent(intent: Intent?): LaunchCommand? {
        if (intent == null) return null
        val uriCmd =
            intent.dataString
                ?.takeIf { it.startsWith("rexapp://", ignoreCase = true) }
                ?.let(::parseUri)
        val extras = intent.extras

        val route = extras?.getString("rex_route")?.trim()?.lowercase() ?: uriCmd?.route
        val blockId =
            extras?.getString("rex_block_id")?.trim()?.takeIf { it.isNotEmpty() }?.let(::decodeUrl)
                ?: uriCmd?.blockId
        val tab = extras?.getString("rex_tab")?.let(DetailTab::fromId) ?: uriCmd?.tab
        val filter =
            extras?.getString("rex_filter")?.takeIf { it.isNotBlank() }?.let(PulseFilter::fromId)
                ?: uriCmd?.filter
        val agents =
            extras?.getString("rex_agent")?.takeIf { it.isNotBlank() }?.let(::parseAgentList)
                ?: uriCmd?.agents
        val sessionId =
            extras
                ?.getString("rex_session_id")
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.let(::decodeUrl) ?: uriCmd?.sessionId
        val query = extras?.getString("rex_query") ?: uriCmd?.query
        val themeId =
            extras?.getString("rex_theme")?.takeIf { it.isNotBlank() }?.let(ThemeId::fromId)
                ?: uriCmd?.themeId
        val bridgeUrl =
            extras?.getString("rex_bridge_url")?.trim()?.takeIf { it.isNotEmpty() }
                ?: uriCmd?.bridgeUrl
        val demoMode = parseBooleanExtra(intent, "rex_demo") ?: uriCmd?.demoMode
        val voiceSheetOpen =
            when (extras?.getString("rex_voice_sheet")?.trim()?.lowercase()) {
                "open",
                "true",
                "1" -> true
                "closed",
                "false",
                "0" -> false
                else -> uriCmd?.voiceSheetOpen
            }
        val voiceSheetFromRoute = if (route == "voice") true else voiceSheetOpen

        val merged =
            LaunchCommand(
                route = route,
                blockId = blockId,
                tab = tab,
                filter = filter,
                agents = agents,
                sessionId = sessionId,
                query = query,
                searchScope = uriCmd?.searchScope,
                themeId = themeId,
                bridgeUrl = bridgeUrl,
                demoMode = demoMode,
                voiceSheetOpen = voiceSheetFromRoute,
                voiceMode = uriCmd?.voiceMode,
                settingsSection = uriCmd?.settingsSection,
            )
        return if (merged.isEmpty) null else merged
    }

    /** Pure URI parser safe to run inside host JVM JUnit tests without Android `Uri`. */
    fun parseUri(raw: String): LaunchCommand? {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("rexapp://", ignoreCase = true)) {
            return null
        }
        // Normalize `rexapp://theme/oled&next=pulse` (ampersand without '?') gracefully.
        val afterScheme = trimmed.substring("rexapp://".length)
        val qIdx = afterScheme.indexOf('?')
        val head = if (qIdx >= 0) afterScheme.substring(0, qIdx) else afterScheme
        val queryPart = if (qIdx >= 0) afterScheme.substring(qIdx + 1) else ""

        val slashIdx = head.indexOf('/')
        val host = (if (slashIdx >= 0) head.substring(0, slashIdx) else head).lowercase()
        val rawPath = if (slashIdx >= 0) head.substring(slashIdx + 1) else ""
        val pathAmp = rawPath.indexOf('&')
        val cleanPath =
            if (pathAmp >= 0 && queryPart.isEmpty()) rawPath.substring(0, pathAmp) else rawPath
        val effectiveQuery =
            if (pathAmp >= 0 && queryPart.isEmpty()) rawPath.substring(pathAmp + 1) else queryPart

        val params = parseQueryParams(effectiveQuery)

        return when (host) {
            "pulse" ->
                LaunchCommand(
                    route = "pulse",
                    filter = params["filter"]?.let(PulseFilter::fromId),
                    agents = params["agent"]?.let(::parseAgentList),
                    sessionId = params["session"]?.takeIf { it.isNotBlank() },
                )

            "spaces" ->
                LaunchCommand(
                    route = "spaces",
                    sessionId = params["session"]?.takeIf { it.isNotBlank() },
                )

            "session" -> {
                val decodedBlock = decodeUrl(cleanPath.trim('/'))
                LaunchCommand(
                    route = "session",
                    blockId = decodedBlock.takeIf { it.isNotBlank() },
                    tab = params["tab"]?.let(DetailTab::fromId),
                )
            }

            "search" ->
                LaunchCommand(
                    route = "search",
                    query = params["q"].orEmpty(),
                    searchScope = params["scope"]?.let(SearchScope::fromWire),
                )

            "voice" ->
                LaunchCommand(
                    route = "voice",
                    voiceSheetOpen = true,
                    voiceMode = params["mode"]?.let(VoiceMode::fromWire),
                    blockId = params["block"]?.takeIf { it.isNotBlank() },
                )

            "settings" ->
                LaunchCommand(
                    route = "settings",
                    settingsSection = params["section"]?.let(SettingsSection::fromId),
                )

            "theme" -> {
                val theme = ThemeId.fromId(cleanPath.trim('/'))
                val next = params["next"]?.trim('/')
                val (nextRoute, nextBlock) =
                    when {
                        next.isNullOrBlank() -> null to null
                        next.startsWith("session/") ->
                            "session" to decodeUrl(next.removePrefix("session/"))
                        else -> next.lowercase() to null
                    }
                LaunchCommand(route = nextRoute, blockId = nextBlock, themeId = theme)
            }

            "demo" ->
                LaunchCommand(
                    route = "pulse",
                    demoMode = true,
                    bridgeUrl = params["bridge"]?.takeIf { it.isNotBlank() && isValidUrl(it) },
                )

            else -> null
        }
    }

    private fun parseAgentList(raw: String): Set<AgentKind> =
        raw.split(',').mapNotNull { AgentKind.fromWire(it) }.toSet()

    private fun parseQueryParams(query: String): Map<String, String> {
        if (query.isBlank()) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for (pair in query.split('&')) {
            if (pair.isBlank()) continue
            val eq = pair.indexOf('=')
            val key = decodeUrl(if (eq >= 0) pair.substring(0, eq) else pair).lowercase()
            val value = if (eq >= 0) decodeUrl(pair.substring(eq + 1)) else ""
            if (key.isNotEmpty()) {
                out[key] = value
            }
        }
        return out
    }

    private fun decodeUrl(value: String): String = runCatching {
        URLDecoder.decode(value, StandardCharsets.UTF_8.name())
    }
        .getOrDefault(value)

    private fun isValidUrl(value: String): Boolean = runCatching {
        val scheme = URI(value).scheme?.lowercase()
        scheme == "http" || scheme == "https"
    }
        .getOrDefault(false)

    private fun parseBooleanExtra(intent: Intent, key: String): Boolean? {
        val extras = intent.extras ?: return null
        if (!extras.containsKey(key)) return null
        @Suppress("DEPRECATION")
        return when (val v = extras.get(key)) {
            is Boolean -> v
            is String ->
                when (v.trim().lowercase()) {
                    "true",
                    "1",
                    "yes" -> true
                    "false",
                    "0",
                    "no" -> false
                    else -> null
                }
            is Int -> v != 0
            else -> null
        }
    }
}
