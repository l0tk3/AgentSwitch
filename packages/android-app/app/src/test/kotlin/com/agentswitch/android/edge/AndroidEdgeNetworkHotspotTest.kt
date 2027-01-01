package com.agentswitch.android.edge

import com.agentswitch.kit.edge.EdgeActivityOutcome
import com.agentswitch.kit.edge.EdgeActivityPillController
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeHotspotInfo
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeTunnelEgressMode
import com.agentswitch.kit.edge.EdgeTunnelState
import com.agentswitch.kit.edge.EdgeTunnelUiItem
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Unit tests for Android hotspot interface scanning, fail-closed source-IP socket binding,
 * system DNS fallback filtering, runtime availability under Wi-Fi/Hotspot/Cellular,
 * `networkEpoch` hotspot rotation, and updated user-facing copy (`#8485`, `#8515`, `#8517`).
 */
class AndroidEdgeNetworkHotspotTest {

    @Test
    fun selectHotspotInfoMatchesSoftApUsbNonStaWlanAndRejectsVpnFakeIpInvalidPrefix() {
        // 1) Rejects VPN, loopback, point-to-point, cellular, STA wlan0, down interfaces, Fake-IP, CGNAT, link-local, public, and /31+/32
        val rejected = listOf(
            AndroidEdgeNetwork.HotspotInterfaceCandidate("tun0", isUp = true, isLoopback = false, isPointToPoint = true, ipv4Links = listOf("10.8.0.1" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("wg0", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("10.66.0.1" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("ppp0", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("10.0.0.1" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("rmnet_data0", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("10.20.0.1" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("lo", isUp = true, isLoopback = true, isPointToPoint = false, ipv4Links = listOf("127.0.0.1" to 8), ipv6Addrs = listOf("::1")),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("wlan0", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("192.168.1.42" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("ap0", isUp = false, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("192.168.43.1" to 24), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("ap1", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("198.18.0.1" to 24, "100.64.0.1" to 24, "169.254.1.1" to 16, "8.8.8.8" to 24), ipv6Addrs = listOf("fe80::1", "fd00:ec2::254")),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("ap2", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("192.168.43.1" to 32), ipv6Addrs = emptyList()),
            AndroidEdgeNetwork.HotspotInterfaceCandidate("swlan1", isUp = true, isLoopback = false, isPointToPoint = false, ipv4Links = listOf("192.168.44.1" to 24), ipv6Addrs = emptyList()),
        )
        assertNull(
            AndroidEdgeNetwork.selectHotspotInfo(
                candidates = rejected,
                staWifiInterfaces = setOf("wlan0"),
                vpnInterfaces = setOf("swlan1"),
            ),
        )

        // 2) Accepts ap0, swlan0, softap0, rndis0, usb0, and concurrent non-STA wlan1 with zero PII in JSON
        for (iface in listOf("ap0", "swlan0", "softap0", "rndis0", "usb0", "wlan1")) {
            val hs = AndroidEdgeNetwork.selectHotspotInfo(
                candidates = listOf(
                    AndroidEdgeNetwork.HotspotInterfaceCandidate(
                        name = iface,
                        isUp = true,
                        isLoopback = false,
                        isPointToPoint = false,
                        ipv4Links = listOf("192.168.43.1" to 24),
                        ipv6Addrs = listOf("fe80::1%$iface", "fd00:4321::1%$iface"),
                    ),
                ),
                staWifiInterfaces = setOf("wlan0"),
            )
            assertNotNull(hs, "expected hotspot match for $iface")
            assertTrue(hs.available)
            assertEquals(iface, hs.interfaceName)
            assertEquals("192.168.43.1", hs.ipv4)
            assertEquals(24, hs.prefixLength)
            assertEquals("192.168.43.0/24", hs.cidr)
            assertEquals(listOf("fd00:4321::1"), hs.ipv6)
            val jsonKeys = hs.toJson().keys
            assertEquals(setOf("available", "interfaceName", "ipv4", "prefixLength", "cidr", "ipv6"), jsonKeys)
        }

        // 3) SoftAP priority beats USB and secondary wlan
        val prioritized = AndroidEdgeNetwork.selectHotspotInfo(
            candidates = listOf(
                AndroidEdgeNetwork.HotspotInterfaceCandidate("wlan1", true, false, false, listOf("192.168.49.1" to 24), emptyList()),
                AndroidEdgeNetwork.HotspotInterfaceCandidate("rndis0", true, false, false, listOf("192.168.42.129" to 24), emptyList()),
                AndroidEdgeNetwork.HotspotInterfaceCandidate("ap0", true, false, false, listOf("192.168.43.1" to 24), emptyList()),
            ),
            staWifiInterfaces = setOf("wlan0"),
        )
        assertEquals("ap0", prioritized?.interfaceName)
    }

    @Test
    fun networkEpochRotatesOnHotspotStartSubnetChangeAndStop() {
        val noHotspot = AndroidEdgeNetwork.computeNetworkEpochFromParts(
            networkHandle = 100L,
            transport = "cellular",
            iface = "rmnet_data0",
            addrs = "10.20.30.40/32",
            hotspot = null,
        )
        val hs1 = EdgeHotspotInfo(true, "ap0", "192.168.43.1", 24, "192.168.43.0/24")
        val hs2 = EdgeHotspotInfo(true, "ap0", "192.168.137.1", 24, "192.168.137.0/24")
        val withHs1 = AndroidEdgeNetwork.computeNetworkEpochFromParts(
            networkHandle = 100L,
            transport = "cellular",
            iface = "rmnet_data0",
            addrs = "10.20.30.40/32",
            hotspot = hs1,
        )
        val withHs2 = AndroidEdgeNetwork.computeNetworkEpochFromParts(
            networkHandle = 100L,
            transport = "cellular",
            iface = "rmnet_data0",
            addrs = "10.20.30.40/32",
            hotspot = hs2,
        )
        val afterStop = AndroidEdgeNetwork.computeNetworkEpochFromParts(
            networkHandle = 100L,
            transport = "cellular",
            iface = "rmnet_data0",
            addrs = "10.20.30.40/32",
            hotspot = null,
        )
        assertNotEquals(noHotspot, withHs1, "enabling hotspot must rotate networkEpoch")
        assertNotEquals(withHs1, withHs2, "hotspot subnet change must rotate networkEpoch")
        assertEquals(noHotspot, afterStop, "disabling hotspot must rotate networkEpoch off hotspot state")
    }

    @Test
    fun sourceIpBoundFactoriesBindExplicitLocalIpAndFailClosedNeverFallingBack() {
        val lost = AtomicBoolean(false)
        val okFactory = AndroidEdgeNetwork.createSourceIpBoundSocketFactory("127.0.0.1") { lost.get() }
        okFactory.createSocket().use { sock ->
            assertTrue(sock.isBound)
            assertEquals("127.0.0.1", sock.localAddress.hostAddress)
        }
        val okUdp = AndroidEdgeNetwork.createSourceIpBoundDatagramSocket("127.0.0.1") { lost.get() }
        okUdp.use { ds ->
            assertTrue(ds.isBound)
            assertEquals("127.0.0.1", ds.localAddress.hostAddress)
        }

        // Custom local bind override must fail closed
        val overrideErr = assertFailsWith<EdgeException> {
            okFactory.createSocket(InetAddress.getByName("127.0.0.1"), 80, InetAddress.getByName("127.0.0.1"), 0)
        }
        assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, overrideErr.code)

        // Marking hotspot lost must fail closed
        lost.set(true)
        assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, assertFailsWith<EdgeException> { okFactory.createSocket() }.code)
        assertEquals(
            EdgeErrorCode.EDGE_WIFI_UNAVAILABLE,
            assertFailsWith<EdgeException> { AndroidEdgeNetwork.createSourceIpBoundDatagramSocket("127.0.0.1") { true } }.code,
        )

        // Unassignable source IP must fail closed with EDGE_WIFI_UNAVAILABLE (NEVER silently fall back to default routing!)
        val badFactory = AndroidEdgeNetwork.createSourceIpBoundSocketFactory("203.0.113.1") { false }
        assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, assertFailsWith<EdgeException> { badFactory.createSocket() }.code)
        assertEquals(
            EdgeErrorCode.EDGE_WIFI_UNAVAILABLE,
            assertFailsWith<EdgeException> { AndroidEdgeNetwork.createSourceIpBoundDatagramSocket("203.0.113.1") { false } }.code,
        )
    }

    @Test
    fun filterSystemDnsServersAndFieldAvailabilityAndHotspotCopy() {
        val filtered = AndroidEdgeNetwork.filterSystemDnsServers(
            rawDnsServers = listOf(
                "127.0.0.1",
                "::1",
                "0.0.0.0",
                "169.254.169.254",
                "100.100.100.200",
                "100.64.0.1",
                "198.18.0.2",
                "fe80::1",
                "fd00:ec2::254",
                "192.168.43.1",
                "223.5.5.5",
                "8.8.8.8",
                "2001:4860:4860::8888",
            ),
            localIps = setOf("192.168.43.1"),
        )
        assertEquals(listOf("223.5.5.5", "8.8.8.8", "2001:4860:4860::8888"), filtered)

        // Cellular & Hotspot are AVAILABLE; VPN-only without hotspot stays UNAVAILABLE
        assertEquals(
            EdgeRuntimeStatus.AVAILABLE.wire,
            AndroidEdgeNetwork.evaluateFieldNetworkAvailability(
                hasBinding = true,
                selectedMissing = false,
                isVpnOnly = false,
                hasWifiOrEthernet = false,
                hasCellular = true,
                hasHotspot = false,
                sdkInt = 35,
                targetSdk = 36,
                permissionGranted = true,
                permanentlyDenied = false,
            ).status,
        )
        assertEquals(
            EdgeRuntimeStatus.AVAILABLE.wire,
            AndroidEdgeNetwork.evaluateFieldNetworkAvailability(
                hasBinding = true,
                selectedMissing = false,
                isVpnOnly = true,
                hasWifiOrEthernet = false,
                hasCellular = false,
                hasHotspot = true,
                sdkInt = 35,
                targetSdk = 36,
                permissionGranted = true,
                permanentlyDenied = false,
            ).status,
        )
        assertEquals(
            "vpn_only_network",
            AndroidEdgeNetwork.evaluateFieldNetworkAvailability(
                hasBinding = true,
                selectedMissing = false,
                isVpnOnly = true,
                hasWifiOrEthernet = false,
                hasCellular = false,
                hasHotspot = false,
                sdkInt = 35,
                targetSdk = 36,
                permissionGranted = true,
                permanentlyDenied = false,
            ).reason,
        )

        // Activity tag for EDGE_WIFI_UNAVAILABLE updated to "无局域网" while wire code stays "edge_wifi_unavailable"
        assertEquals("edge_wifi_unavailable", EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire)
        assertEquals("无局域网", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.FAILED, EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire))

        // Hotspot tunnel approval copy clearly distinguishes hotspot LAN from Wi-Fi
        val hotspotUi = EdgeTunnelUiItem(
            tunnelId = "t-hs",
            state = EdgeTunnelState.PENDING_APPROVAL,
            requesterName = "Mac Studio",
            requesterLabel = "Term",
            allowedSubnet = "192.168.43.0/24",
            egressMode = EdgeTunnelEgressMode.LAN_ONLY,
            canOptIntoPublicEgress = true,
            publicEgressEpoch = 1L,
            networkTransport = "cellular",
            networkEpoch = "net:cellular:hs-1",
            ttlSec = 300,
            idleTimeoutSec = 180,
            dnsServer = null,
            activeStreams = 0,
            bytesIn = 0L,
            bytesOut = 0L,
            approvalRemainingMs = 25_000L,
            expiresAt = System.currentTimeMillis() + 25_000L,
            isHotspotLan = true,
        )
        val hsLanOnly = tunnelApprovalCopy(hotspotUi, allowPublicChecked = false)
        assertFalse(hsLanOnly.includesPublic)
        assertNull(hsLanOnly.costNotice)
        assertTrue(hsLanOnly.headline.contains("热点局域网") && hsLanOnly.headline.contains("192.168.43.0/24"))

        val hsLanAndPub = tunnelApprovalCopy(hotspotUi, allowPublicChecked = true)
        assertTrue(hsLanAndPub.includesPublic)
        assertNotNull(hsLanAndPub.costNotice)
        assertTrue(hsLanAndPub.badge.contains("热点局域网") && hsLanAndPub.badge.contains("公网"))
    }

    @Test
    fun vpnHotspotDropsVpnUpstreamAndBroadcastlessHotspotDriftRotatesEpochWithZeroLag() {
        // 1) VPN-only upstream + active hotspot drops VPN to hotspot-only (#8535 ②)
        assertTrue(AndroidEdgeNetwork.shouldDropVpnUpstreamForHotspot(rawChosenIsVpn = true, hasActiveHotspot = true, hasPinnedHandle = false))
        assertFalse(AndroidEdgeNetwork.shouldDropVpnUpstreamForHotspot(rawChosenIsVpn = false, hasActiveHotspot = true, hasPinnedHandle = false))
        assertFalse(AndroidEdgeNetwork.shouldDropVpnUpstreamForHotspot(rawChosenIsVpn = true, hasActiveHotspot = false, hasPinnedHandle = false))
        assertFalse(AndroidEdgeNetwork.shouldDropVpnUpstreamForHotspot(rawChosenIsVpn = true, hasActiveHotspot = true, hasPinnedHandle = true))

        // 2) Broadcast-less hotspot start/stop rotates epoch, fires cancelables, and clears throttle timestamp immediately (#8535 ④, #8536)
        var monoMs = 10_000L
        val hs = EdgeHotspotInfo(true, "ap0", "192.168.43.1", 24, "192.168.43.0/24")
        var liveHotspot: EdgeHotspotInfo? = null
        var epochChanges = 0
        var canceledCount = 0
        val drift = AndroidEdgeNetwork.HotspotDriftCoordinator(
            nowMonoMs = { monoMs },
            scanHotspot = { liveHotspot },
            onEpochChanged = { epochChanges += 1 },
            rescanIntervalMs = 500L,
        )

        val baseEpoch = drift.currentBindingEpoch()
        assertNull(drift.hotspot)

        // Broadcast-less hotspot START detected after rescan interval -> rotates epoch
        liveHotspot = hs
        monoMs += 500L
        val hsEpoch = drift.currentBindingEpoch()
        assertNotEquals(baseEpoch, hsEpoch, "broadcast-less hotspot start must rotate networkEpoch")
        assertEquals(hs, drift.hotspot)
        assertEquals(1, epochChanges)

        drift.registerCancelable { canceledCount += 1 }

        // Broadcast-less hotspot STOP detected by verifyHotspotStillPresent -> rotates epoch, fires cancelables,
        // and leaves ZERO throttle lag for immediate currentBindingEpoch() check!
        liveHotspot = null
        monoMs += 500L
        assertFalse(drift.verifyHotspotStillPresent(hs), "stopped hotspot must fail verification")
        assertEquals(1, canceledCount, "broadcast-less hotspot drop must cancel active cancelables")
        assertEquals(2, epochChanges, "broadcast-less hotspot drop must notify epoch change")
        assertEquals(baseEpoch, drift.currentBindingEpoch(), "immediate currentBindingEpoch() must see rotated epoch with 0ms lag")
        assertNull(drift.hotspot)
    }
}
