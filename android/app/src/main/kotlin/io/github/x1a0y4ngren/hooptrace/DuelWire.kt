package io.github.x1a0y4ngren.hooptrace

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.nio.ByteBuffer

internal object DuelWire {
    const val MAX_MESSAGE_BYTES = 8192
    private val ipv4Pattern = Regex("(?:0|[1-9][0-9]{0,2})(?:\\.(?:0|[1-9][0-9]{0,2})){3}")

    fun write(output: DataOutputStream, message: String) {
        val bytes = message.toByteArray(Charsets.UTF_8)
        if (bytes.size !in 1..MAX_MESSAGE_BYTES) throw IOException("Invalid duel frame size")
        output.writeInt(bytes.size)
        output.write(bytes)
        output.flush()
    }

    fun read(input: DataInputStream): String {
        val length = input.readInt()
        if (length !in 1..MAX_MESSAGE_BYTES) throw IOException("Invalid duel frame size")
        val bytes = ByteArray(length)
        input.readFully(bytes)
        return Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString()
    }

    fun privateAddress(text: String): Inet4Address? {
        if (!ipv4Pattern.matches(text)) return null
        val parts = text.split('.').map(String::toInt)
        if (parts.any { it !in 0..255 }) return null
        val bytes = ByteArray(4) { parts[it].toByte() }
        return (InetAddress.getByAddress(bytes) as Inet4Address).takeIf { it.isSiteLocalAddress }
    }

    fun sharesSubnet(first: Inet4Address, second: Inet4Address, prefix: Int): Boolean {
        if (prefix !in 1..32 || !first.isSiteLocalAddress || !second.isSiteLocalAddress) return false
        val shift = 32 - prefix
        return ByteBuffer.wrap(first.address).int ushr shift == ByteBuffer.wrap(second.address).int ushr shift
    }
}
