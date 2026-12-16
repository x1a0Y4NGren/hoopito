package io.github.x1a0y4ngren.hooptrace

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Collections
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import javax.security.auth.x500.X500Principal

/** The Flutter room owns guest approval and the match protocol. This bridge only transports frames. */
internal class DuelTransportPlugin(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
) : AutoCloseable {
    private val main = Handler(Looper.getMainLooper())
    private val operations = Executors.newSingleThreadExecutor()
    private val readers = Executors.newCachedThreadPool()
    private val deadlines = Executors.newSingleThreadScheduledExecutor()
    private val channel = MethodChannel(messenger, CHANNEL)
    private val connectivity = activity.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val sessionLock = Any()
    @Volatile private var room: Room? = null
    @Volatile private var disposed = false
    private var pendingScan: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "host" -> run(result) { host() }
            "connect" -> run(result) {
                connect(
                    requireNotNull(call.argument<String>("address")),
                    requireNotNull(call.argument<Int>("port")),
                    requireNotNull(call.argument<String>("fingerprint")),
                )
                null
            }
            "send" -> {
                // Capture the connection now so a queued message cannot reach a replacement guest.
                val peer = room?.readyPeer()
                run(result) {
                    peer ?: throw IOException("No duel peer")
                    val message = requireNotNull(call.argument<String>("message"))
                    val timeout = deadlines.schedule({ peer.close() }, IO_TIMEOUT.toLong(), TimeUnit.MILLISECONDS)
                    try {
                        DuelWire.write(peer.output, message)
                    } finally {
                        timeout.cancel(false)
                    }
                    null
                }
            }
            "disconnect" -> {
                room?.disconnect()
                result.success(null)
            }
            "close" -> {
                // Interrupt a handshake immediately. The queued action also closes any room
                // that was in the process of being created when this call arrived.
                replaceRoom(null)
                run(result) {
                    replaceRoom(null)
                    null
                }
            }
            "qr" -> run(result) { makeQr(requireNotNull(call.argument<String>("text"))) }
            "scan" -> scan(call.argument("prompt"), result)
            else -> result.notImplemented()
        }
    }

    private fun run(result: MethodChannel.Result, action: () -> Any?) {
        if (disposed) {
            result.error("transport", null, null)
            return
        }
        operations.execute {
            try {
                val value = action()
                main.post { if (!disposed) result.success(value) }
            } catch (_: Exception) {
                // Arguments can contain an invitation or address. Don't include them in diagnostics.
                main.post { if (!disposed) result.error("transport", null, null) }
            }
        }
    }

    private fun host(): Map<String, Any> {
        replaceRoom(null)
        val addresses = localWifiAddresses()
        if (addresses.isEmpty()) throw IOException("No local Wi-Fi address")
        // A process killed during a room cannot delete its app-private key.
        // Clear unused room identities before generating a new one.
        val store = androidKeyStore()
        Collections.list(store.aliases())
            .filter { it.startsWith(ROOM_KEY_PREFIX) }
            .forEach(store::deleteEntry)
        val alias = "$ROOM_KEY_PREFIX${UUID.randomUUID()}"
        val identity = createIdentity(alias)
        val session = Room(identity)
        try {
            var port = 0
            for ((address, prefix) in addresses) {
                val listener = identity.context.serverSocketFactory.createServerSocket() as SSLServerSocket
                try {
                    listener.enabledProtocols = tlsProtocols(listener.supportedProtocols)
                    listener.bind(InetSocketAddress(address, port), 2)
                    port = listener.localPort
                    session.listeners.add(Listener(listener, address, prefix))
                } catch (_: IOException) {
                    listener.close()
                }
            }
            if (session.listeners.isEmpty()) throw IOException("Could not bind a local duel listener")
            replaceRoom(session)
            for (listener in session.listeners) readers.execute { acceptOn(session, listener) }
            return mapOf(
                "addresses" to session.listeners.map { it.address.hostAddress!! },
                "port" to port,
                "fingerprint" to identity.fingerprint,
            )
        } catch (error: Exception) {
            if (room === session) replaceRoom(null)
            else session.close()
            throw error
        }
    }

    private fun connect(address: String, port: Int, fingerprint: String) {
        val remote = DuelWire.privateAddress(address) ?: throw IOException("Invalid duel address")
        require(port in 1..65535 && FINGERPRINT.matches(fingerprint))
        val network = connectivity.allNetworks.firstOrNull { candidate ->
            connectivity.getNetworkCapabilities(candidate)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true &&
                connectivity.getLinkProperties(candidate)?.linkAddresses?.any { link ->
                    val local = link.address as? Inet4Address
                    local != null && local != remote && DuelWire.sharesSubnet(local, remote, link.prefixLength)
                } == true
        } ?: throw IOException("No Wi-Fi route to duel host")

        val trusted = fingerprint.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val tls = SSLContext.getInstance("TLS")
        tls.init(null, arrayOf(PinnedServer(trusted)), SecureRandom())

        val session = Room()
        replaceRoom(session)
        val peer = Peer(network.socketFactory.createSocket())
        if (!session.reserve(peer)) {
            peer.close()
            throw IOException("Duel room closed")
        }
        try {
            peer.raw.connect(InetSocketAddress(remote, port), CONNECT_TIMEOUT)
            val socket = tls.socketFactory.createSocket(peer.raw, address, port, true) as SSLSocket
            socket.enabledProtocols = tlsProtocols(socket.supportedProtocols)
            preparePeer(session, peer, socket)
            readers.execute { receive(session, peer) }
        } catch (error: Exception) {
            session.finish(peer)
            throw error
        }
    }

    private fun acceptOn(session: Room, listener: Listener) {
        while (room === session) {
            val socket = try {
                listener.socket.accept() as SSLSocket
            } catch (_: IOException) {
                return
            }
            val remote = socket.inetAddress as? Inet4Address
            if (remote == null || !DuelWire.sharesSubnet(listener.address, remote, listener.prefix)) {
                socket.close()
                continue
            }
            val peer = Peer(socket)
            if (!session.reserve(peer)) {
                peer.close()
                continue
            }
            try {
                preparePeer(session, peer, socket)
                receive(session, peer)
            } catch (_: IOException) {
                session.finish(peer)
            }
        }
    }

    private fun preparePeer(session: Room, peer: Peer, socket: SSLSocket) {
        peer.tls = socket
        socket.soTimeout = IO_TIMEOUT
        socket.tcpNoDelay = true
        val timeout = deadlines.schedule({ peer.close() }, IO_TIMEOUT.toLong(), TimeUnit.MILLISECONDS)
        try {
            socket.startHandshake()
        } finally {
            timeout.cancel(false)
        }
        socket.soTimeout = 0
        peer.output = DataOutputStream(socket.outputStream)
        if (!session.markReady(peer)) throw IOException("Duel room closed")
    }

    private fun receive(session: Room, peer: Peer) {
        try {
            val input = DataInputStream(requireNotNull(peer.tls).inputStream)
            while (session.readyPeer() === peer) {
                val message = DuelWire.read(input)
                session.deliver(peer, message)
            }
        } catch (_: IOException) {
            // EOF and malformed frames both terminate this connection.
        } finally {
            session.finish(peer)
        }
    }

    private fun replaceRoom(next: Room?) {
        val previous = synchronized(sessionLock) {
            if (disposed && next != null) throw IOException("Duel transport closed")
            room.also { room = next }
        }
        previous?.close()
    }

    private fun emit(session: Room, method: String, payload: String? = null) {
        main.post {
            if (!disposed && room === session) channel.invokeMethod(method, payload)
        }
    }

    private inner class Room(private val identity: Identity? = null) {
        val listeners = mutableListOf<Listener>()
        private var peer: Peer? = null
        private var ready = false
        private var closed = false

        @Synchronized fun reserve(candidate: Peer): Boolean {
            if (closed || peer != null) return false
            peer = candidate
            return true
        }

        @Synchronized fun markReady(candidate: Peer): Boolean {
            if (peer !== candidate || closed) return false
            ready = true
            emit(this, "connected")
            return true
        }

        @Synchronized fun readyPeer(): Peer? = if (ready) peer else null

        @Synchronized fun deliver(candidate: Peer, message: String) {
            if (ready && candidate === peer) emit(this, "message", message)
        }

        @Synchronized fun finish(candidate: Peer) {
            candidate.close()
            if (peer !== candidate) return
            peer = null
            if (ready && !closed) emit(this, "disconnected")
            ready = false
        }

        @Synchronized fun disconnect() {
            peer?.let(::finish)
        }

        @Synchronized fun close() {
            if (closed) return
            closed = true
            disconnect()
            listeners.forEach { runCatching { it.socket.close() } }
            identity?.let { runCatching { androidKeyStore().deleteEntry(it.alias) } }
        }
    }

    private class Peer(val raw: Socket) {
        @Volatile var tls: SSLSocket? = null
        lateinit var output: DataOutputStream

        fun close() {
            runCatching { raw.close() }
            if (tls !== raw) runCatching { tls?.close() }
        }
    }

    private data class Listener(val socket: SSLServerSocket, val address: Inet4Address, val prefix: Int)
    private data class Identity(val alias: String, val context: SSLContext, val fingerprint: String)

    private fun localWifiAddresses(): List<Pair<Inet4Address, Int>> {
        val wifiInterfaces = connectivity.allNetworks.mapNotNull { network ->
            if (connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) null
            else connectivity.getLinkProperties(network)?.interfaceName
        }.toSet()
        // The tethering interface may be absent from ConnectivityManager's networks.
        // Bind to concrete Wi-Fi/AP interfaces, avoiding wildcard, cellular and VPN listeners.
        return Collections.list(NetworkInterface.getNetworkInterfaces())
            .filter { it.isUp && (it.name in wifiInterfaces || WIFI_INTERFACE.matches(it.name)) }
            .flatMap { network ->
                network.interfaceAddresses.mapNotNull { link ->
                    val address = link.address as? Inet4Address
                    address?.takeIf { it.isSiteLocalAddress && link.networkPrefixLength in 1..32 }
                        ?.let { it to link.networkPrefixLength.toInt() }
                }
            }
            .distinctBy { it.first }
            .take(4)
    }

    private fun scan(prompt: String?, result: MethodChannel.Result) {
        if (pendingScan != null || disposed) {
            result.error("scan", null, null)
            return
        }
        pendingScan = result
        val options = ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            .setBeepEnabled(false).setTimeout(45_000).setOrientationLocked(false)
        options.setPrompt(prompt ?: "")
        try {
            activity.startActivityForResult(options.createScanIntent(activity), SCAN_REQUEST)
        } catch (_: Exception) {
            pendingScan = null
            result.error("scan", null, null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != SCAN_REQUEST) return false
        val result = pendingScan ?: return true
        pendingScan = null
        val contents = if (resultCode == Activity.RESULT_OK) ScanContract().parseResult(resultCode, data).contents else null
        result.success(contents?.takeIf { it.length <= MAX_QR_LENGTH })
        return true
    }

    override fun close() {
        disposed = true
        channel.setMethodCallHandler(null)
        pendingScan?.success(null)
        pendingScan = null
        replaceRoom(null)
        operations.shutdownNow()
        readers.shutdownNow()
        deadlines.shutdownNow()
    }

    private companion object {
        const val CHANNEL = "io.github.x1a0y4ngren.hooptrace/duel_transport"
        const val SCAN_REQUEST = 0x64e1
        const val MAX_QR_LENGTH = 1024
        const val CONNECT_TIMEOUT = 2500
        const val IO_TIMEOUT = 4500
        const val ROOM_KEY_PREFIX = "hoopito.duel."
        val FINGERPRINT = Regex("[0-9a-f]{64}")
        val WIFI_INTERFACE = Regex("(wlan|ap|softap|swlan|wifi)[0-9]+")

        fun tlsProtocols(supported: Array<String>): Array<String> =
            supported.filter { it == "TLSv1.3" || it == "TLSv1.2" }.toTypedArray()

        fun makeQr(value: String): ByteArray {
            require(value.length in 1..MAX_QR_LENGTH)
            val size = 384
            val matrix = QRCodeWriter().encode(value, BarcodeFormat.QR_CODE, size, size)
            val pixels = IntArray(size * size) { if (matrix.get(it % size, it / size)) android.graphics.Color.BLACK else android.graphics.Color.WHITE }
            val bitmap = Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888)
            return try {
                ByteArrayOutputStream().use { output ->
                    check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output))
                    output.toByteArray()
                }
            } finally {
                bitmap.recycle()
            }
        }

        fun androidKeyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

        fun createIdentity(alias: String): Identity {
            val store = androidKeyStore()
            try {
                val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
                generator.initialize(
                    KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                        .setDigests(
                            KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256,
                            KeyProperties.DIGEST_SHA384, KeyProperties.DIGEST_SHA512,
                        )
                        .setCertificateSubject(X500Principal("CN=Hoopito Duel"))
                        .build(),
                )
                generator.generateKeyPair()
                val key = store.getKey(alias, null) as PrivateKey
                val certificate = store.getCertificate(alias) as X509Certificate
                val context = SSLContext.getInstance("TLS")
                context.init(arrayOf(RoomKey(alias, key, certificate)), null, SecureRandom())
                return Identity(alias, context, sha256(certificate).joinToString("") { "%02x".format(it) })
            } catch (error: Exception) {
                runCatching { store.deleteEntry(alias) }
                throw error
            }
        }

        fun sha256(certificate: X509Certificate): ByteArray =
            MessageDigest.getInstance("SHA-256").digest(certificate.encoded)
    }

    private class RoomKey(
        private val alias: String,
        private val key: PrivateKey,
        private val certificate: X509Certificate,
    ) : X509ExtendedKeyManager() {
        override fun getPrivateKey(requested: String?) = key.takeIf { requested == alias }
        override fun getCertificateChain(requested: String?) = arrayOf(certificate).takeIf { requested == alias }
        override fun getClientAliases(type: String?, issuers: Array<out Principal>?) = null
        override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = null
        override fun getServerAliases(type: String?, issuers: Array<out Principal>?) = arrayOf(alias).takeIf { type == "EC" }
        override fun chooseServerAlias(type: String?, issuers: Array<out Principal>?, socket: Socket?) = alias.takeIf { type == "EC" }
    }

    private class PinnedServer(private val trusted: ByteArray) : X509TrustManager {
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val certificate = chain?.firstOrNull() ?: throw CertificateException()
            if (!MessageDigest.isEqual(trusted, sha256(certificate))) throw CertificateException()
            certificate.checkValidity()
        }

        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            throw CertificateException()
        }
    }
}
