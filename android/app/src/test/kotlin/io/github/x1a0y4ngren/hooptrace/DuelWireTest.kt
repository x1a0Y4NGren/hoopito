package io.github.x1a0y4ngren.hooptrace

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException

class DuelWireTest {
    @Test fun separatesMessagesAndKeepsUnicode() {
        val bytes = ByteArrayOutputStream()
        val output = DataOutputStream(bytes)
        DuelWire.write(output, "红方 +2")
        DuelWire.write(output, "{\"request\":2}")
        val input = DataInputStream(ByteArrayInputStream(bytes.toByteArray()))
        assertEquals("红方 +2", DuelWire.read(input))
        assertEquals("{\"request\":2}", DuelWire.read(input))
    }

    @Test fun rejectsMalformedOrOversizedFramesBeforeDispatch() {
        expectIoFailure {
            DuelWire.read(DataInputStream(ByteArrayInputStream(byteArrayOf(127, 0, 0, 0))))
        }
        expectIoFailure {
            DuelWire.read(DataInputStream(ByteArrayInputStream(byteArrayOf(0, 0, 0, 1, -1))))
        }
        expectIoFailure {
            DuelWire.read(DataInputStream(ByteArrayInputStream(byteArrayOf(0, 0, 0, 3, 65))))
        }
        val bytes = ByteArrayOutputStream()
        expectIoFailure {
            DuelWire.write(DataOutputStream(bytes), "球".repeat(3000))
        }
        assertEquals(0, bytes.size())
    }

    @Test fun acceptsOnlyPrivateNumericAddressesOnTheSameSubnet() {
        val host = DuelWire.privateAddress("192.168.41.1")!!
        val guest = DuelWire.privateAddress("192.168.41.2")!!
        assertTrue(DuelWire.sharesSubnet(host, guest, 24))
        assertFalse(DuelWire.sharesSubnet(host, guest, 32))
        assertFalse(DuelWire.sharesSubnet(host, DuelWire.privateAddress("10.0.0.2")!!, 24))
        for (address in listOf("https://10.0.0.2", "192.168.001.1", "0.0.0.0", "8.8.8.8", "127.0.0.1", "172.32.0.1", "::1")) {
            assertEquals(null, DuelWire.privateAddress(address))
        }
    }

    private fun expectIoFailure(block: () -> Unit) {
        try {
            block()
            fail("Expected the invalid frame to be rejected")
        } catch (_: IOException) {
            // Invalid input never reaches the Flutter callback.
        }
    }
}
