package dev.nathan.rex

import dev.nathan.rex.model.HostUrls
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.ConnectionPhase
import dev.nathan.rex.transport.DirectRexTransport
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HostUrlsTest {
    @Test
    fun shortLabelIsTheFirstDnsLabel() {
        assertEquals("my-mac", HostUrls.shortLabel("https://my-mac.example.ts.net:8460"))
        assertEquals("my-mac-rex", HostUrls.shortLabel("https://my-mac-rex.example.ts.net/"))
        assertEquals("my-mac", HostUrls.shortLabel("my-mac.example.ts.net:8460"))
    }

    @Test
    fun shortLabelKeepsIpLiteralsWhole() {
        assertEquals("10.0.2.2", HostUrls.shortLabel("http://10.0.2.2:7460"))
        assertEquals("[::1]", HostUrls.shortLabel("http://[::1]:7460"))
    }

    @Test
    fun blankOrHostlessUrlsHaveNoLabel() {
        assertNull(HostUrls.shortLabel(""))
        assertNull(HostUrls.shortLabel("   "))
        assertNull(HostUrls.shortLabel("https://"))
    }

    @Test
    fun portLinksPreferTheBridgeHostOverTheRexNode() {
        assertEquals(
            "http://my-mac.example.ts.net:3000",
            HostUrls.macPortUrl(
                3000,
                bridgeUrl = "https://my-mac.example.ts.net:8460",
                directRexUrl = "https://my-mac-rex.example.ts.net",
            ),
        )
        assertEquals(
            "http://my-mac-rex.example.ts.net:3000",
            HostUrls.macPortUrl(
                3000,
                bridgeUrl = "",
                directRexUrl = "https://my-mac-rex.example.ts.net",
            ),
        )
        assertEquals("http://localhost:3000", HostUrls.macPortUrl(3000, "", ""))
    }

    // A fresh install without local.properties defaults starts with blank URLs; OkHttp throws on
    // those, so the transports must stay idle instead of crashing the app at launch.
    @Test
    fun blankUrlsLeaveTransportsIdleAndFlagged() {
        val bridge = BridgeTransport("")
        val direct = DirectRexTransport(rawBaseUrl = "", bosunDirectUrl = "", preferences = null)

        bridge.start()
        bridge.onAppForeground()
        direct.start()
        direct.onAppForeground()

        for (status in listOf(bridge.connectionStatus.value, direct.connectionStatus.value)) {
            assertTrue(status.urlMissing)
            assertEquals(ConnectionPhase.DISCONNECTED, status.phase)
        }
        assertEquals("No bridge URL", bridge.connectionStatus.value.hostName)

        bridge.stop()
        direct.stop()
    }
}
