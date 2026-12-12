package dev.nathan.rex.model

import java.net.URI

/** Host names derived from the URLs the user configured, so no tailnet name lives in the code. */
object HostUrls {
    /**
     * Host of [url], or null when it is blank or does not parse. A bare `host:port` counts, since
     * the transports accept one and assume `wss://`.
     */
    fun host(url: String): String? {
        val trimmed = url.trim()

        if (trimmed.isEmpty()) {
            return null
        }

        val withScheme = if ("://" in trimmed) trimmed else "https://$trimmed"

        return runCatching { URI(withScheme).host }.getOrNull()?.takeIf { it.isNotBlank() }
    }

    /**
     * Short name for the status pill: the first DNS label (`my-mac` for `my-mac.example.ts.net`),
     * or the whole address for IP literals, whose first label means nothing on its own.
     */
    fun shortLabel(url: String): String? {
        val host = host(url) ?: return null
        val isIpLiteral = host.contains(':') || host.all { it.isDigit() || it == '.' }

        return if (isIpLiteral) host else host.substringBefore('.')
    }

    /**
     * Link to a port listening on the Mac. The bridge URL names the Mac itself, while a Direct Rex
     * URL names Rex's own tsnet node, which serves nothing else, so it is only the fallback.
     */
    fun macPortUrl(port: Int, bridgeUrl: String, directRexUrl: String): String {
        val host = host(bridgeUrl) ?: host(directRexUrl) ?: "localhost"

        return "http://$host:$port"
    }
}
