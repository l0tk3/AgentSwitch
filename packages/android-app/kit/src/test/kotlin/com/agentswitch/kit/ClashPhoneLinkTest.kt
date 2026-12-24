package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.ClashPhone
import com.agentswitch.kit.api.EndpointKind
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class ClashPhoneLinkTest {

    private val lanPrimary = ClashPhone.Link(kind = "lan", url = "http://192.168.1.5:4713/clash/sub")
    private val lanSecond = ClashPhone.Link(kind = "lan", url = "http://10.0.0.12:4713/clash/sub")
    private val tailnet = ClashPhone.Link(kind = "tailnet", url = "http://100.64.0.9:4713/clash/sub")
    private val tailnetDns = ClashPhone.Link(kind = "tailnet", url = "http://mac.tail123.ts.net:4713/clash/sub")

    @Test
    fun exactHostMatchWinsOverEarlierSameKindLink() {
        val phone = ClashPhone(on = true, listening = true, links = listOf(lanPrimary, lanSecond, tailnet))
        val endpoint = APIEndpoint(host = "10.0.0.12", port = 4713, kind = EndpointKind.Lan)

        assertEquals(lanSecond, phone.preferredLink(endpoint))
        assertEquals(listOf(lanPrimary, tailnet), phone.otherLinks(endpoint))
    }

    @Test
    fun exactHostMatchIsCaseInsensitiveAndStripsIpv6Brackets() {
        val ipv6 = ClashPhone.Link(kind = "tailnet", url = "http://[FD7A:115C:A1E0::1]:4713/clash/sub")
        val phone = ClashPhone(on = true, listening = true, links = listOf(lanPrimary, ipv6))
        val endpoint = APIEndpoint(host = "fd7a:115c:a1e0::1", port = 4713, kind = EndpointKind.Tailnet)

        assertEquals(ipv6, phone.preferredLink(endpoint))
        assertEquals(listOf(lanPrimary), phone.otherLinks(endpoint))
    }

    @Test
    fun tailscaleFallbackMatchesByKindOrHostPattern() {
        val phone = ClashPhone(on = true, listening = true, links = listOf(lanPrimary, tailnet))

        val byKind = APIEndpoint(host = "mac-mini.tail99.ts.net", port = 4713, kind = EndpointKind.Tailnet)
        assertEquals(tailnet, phone.preferredLink(byKind))

        val by100Host = APIEndpoint(host = "100.88.1.2", port = 4713, kind = EndpointKind.Lan)
        assertEquals(tailnet, phone.preferredLink(by100Host))

        val byTsNetHost = APIEndpoint(host = "my-mac.tail123.ts.net", port = 4713, kind = EndpointKind.Lan)
        assertEquals(tailnet, phone.preferredLink(byTsNetHost))
    }

    @Test
    fun wifiFallbackMatchesLanForLanAndBonjourEndpoints() {
        val phone = ClashPhone(on = true, listening = true, links = listOf(tailnet, tailnetDns, lanPrimary))

        val bonjour = APIEndpoint(host = "Mac-mini.local", port = 4713, kind = EndpointKind.Bonjour)
        assertEquals(lanPrimary, phone.preferredLink(bonjour))
        assertEquals(listOf(tailnet, tailnetDns), phone.otherLinks(bonjour))

        val differentLan = APIEndpoint(host = "192.168.1.99", port = 4713, kind = EndpointKind.Lan)
        assertEquals(lanPrimary, phone.preferredLink(differentLan))
    }

    @Test
    fun fallsBackToFirstLinkWhenNoEndpointOrNoFamilyMatch() {
        val lanOnly = ClashPhone(on = true, listening = true, links = listOf(lanPrimary, lanSecond))
        assertEquals(lanPrimary, lanOnly.preferredLink(null))
        assertEquals(lanPrimary, lanOnly.preferredLink(APIEndpoint(host = "100.64.0.9", port = 4713, kind = EndpointKind.Tailnet)))
        assertEquals(listOf(lanSecond), lanOnly.otherLinks(null))

        val empty = ClashPhone(on = true, listening = false, links = emptyList())
        assertNull(empty.preferredLink(null))
        assertEquals(emptyList(), empty.otherLinks(null))
    }
}
