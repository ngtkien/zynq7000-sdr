package lab.ofdm.livevideo

import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

interface IiodPipe : Closeable {
    fun writeAll(data: ByteArray, offset: Int = 0, length: Int = data.size)
    fun readExact(dest: ByteArray, offset: Int = 0, length: Int = dest.size)
    fun readLine(): String
}

interface IiodConnection : Closeable {
    val transportName: String
    val controlPipe: IiodPipe
    val dataPipe: IiodPipe
    val sharesDataPipeWithControl: Boolean
}

abstract class BufferedIiodPipe(
    bufSize: Int = 16384,
    private val maxLineBytes: Int = MAX_LINE_BYTES,
) : IiodPipe {
    private val readBuf: ByteArray
    private var bufPos = 0
    private var bufLimit = 0

    init {
        require(bufSize > 0) { "bufSize must be positive: $bufSize" }
        require(maxLineBytes > 0) { "maxLineBytes must be positive: $maxLineBytes" }
        readBuf = ByteArray(bufSize)
    }

    protected abstract fun readChunk(dest: ByteArray): Int

    private fun refill() {
        val n = readChunk(readBuf)
        if (n <= 0) throw EOFException("IIOD pipe closed or timed out ($n)")
        bufPos = 0
        bufLimit = n
    }

    override fun readExact(dest: ByteArray, offset: Int, length: Int) {
        require(offset >= 0 && length >= 0 && offset <= dest.size - length) {
            "Invalid readExact range: offset=$offset length=$length destSize=${dest.size}"
        }
        var remaining = length
        var dstOff = offset
        while (remaining > 0) {
            if (bufPos >= bufLimit) refill()
            val take = minOf(remaining, bufLimit - bufPos)
            System.arraycopy(readBuf, bufPos, dest, dstOff, take)
            bufPos += take
            dstOff += take
            remaining -= take
        }
    }

    override fun readLine(): String {
        val line = ByteArrayOutputStream(64)
        while (true) {
            if (bufPos >= bufLimit) refill()
            var found = -1
            for (i in bufPos until bufLimit) {
                if (readBuf[i] == '\n'.code.toByte()) {
                    found = i
                    break
                }
            }
            if (found >= 0) {
                val len = found - bufPos
                if (line.size() + len > maxLineBytes) {
                    throw IOException("IIOD response line exceeds max $maxLineBytes bytes")
                }
                if (len > 0) line.write(readBuf, bufPos, len)
                bufPos = found + 1
                val s = line.toString(Charsets.UTF_8.name())
                return if (s.endsWith("\r")) s.substring(0, s.length - 1) else s
            } else {
                val len = bufLimit - bufPos
                if (line.size() + len > maxLineBytes) {
                    throw IOException("IIOD response line exceeds max $maxLineBytes bytes")
                }
                line.write(readBuf, bufPos, len)
                bufPos = bufLimit
            }
        }
    }

    companion object {
        /** Upper bound for single iiod status/length line to prevent OOM on unterminated streams. */
        const val MAX_LINE_BYTES = 64 * 1024
    }
}

class TcpIiodPipe(
    host: String,
    port: Int = IIOD_PORT,
    connectTimeoutMs: Int = 4000,
    soTimeoutMs: Int = 5000,
) : BufferedIiodPipe() {
    private val socket = Socket()
    private val input: InputStream
    private val output: OutputStream

    init {
        socket.connect(InetSocketAddress(host, port), connectTimeoutMs)
        socket.soTimeout = soTimeoutMs
        socket.tcpNoDelay = true
        input = socket.getInputStream()
        output = socket.getOutputStream()
    }

    override fun writeAll(data: ByteArray, offset: Int, length: Int) {
        require(offset >= 0 && length >= 0 && offset <= data.size - length) {
            "Invalid writeAll range: offset=$offset length=$length dataSize=${data.size}"
        }
        output.write(data, offset, length)
        output.flush()
    }

    override fun readChunk(dest: ByteArray): Int = input.read(dest)

    override fun close() {
        try {
            socket.close()
        } catch (_: Exception) {
        }
    }

    companion object {
        const val IIOD_PORT = 30431
    }
}

class TcpIiodTransport(rawUri: String) : IiodConnection {
    val host: String = stripIpPrefix(rawUri).also {
        if (it.isBlank()) throw IOException("IIOD TCP host is blank")
    }
    override val transportName: String = "TCP ip:$host"
    override val controlPipe: IiodPipe = TcpIiodPipe(host)
    override val dataPipe: IiodPipe = try {
        TcpIiodPipe(host)
    } catch (e: Exception) {
        controlPipe.close()
        throw e
    }
    override val sharesDataPipeWithControl: Boolean = false

    override fun close() {
        try {
            dataPipe.close()
        } finally {
            controlPipe.close()
        }
    }

    companion object {
        fun stripIpPrefix(uri: String): String {
            val trimmed = uri.trim()
            return if (trimmed.startsWith("ip:", ignoreCase = true)) {
                trimmed.substring(3).trim()
            } else {
                trimmed
            }
        }
    }
}

/**
 * Direct Android UsbManager implementation of libiio's v0.25 USB backend (IIOUSBD).
 *
 * Matches the "IIO" USB interface, pairs interleaved IN/OUT bulk endpoints into pipe_id 0..N-1,
 * issues vendor control transfers RESET_PIPES / OPEN_PIPE / CLOSE_PIPE, and chunks bulk I/O
 * to <= 16384 bytes per transfer.
 */
class UsbIiodTransport(
    usbManager: UsbManager,
    device: UsbDevice,
) : IiodConnection {
    private val connection: UsbDeviceConnection
    private val usbInterface: UsbInterface
    private val openedPipeIds = ArrayList<Int>(2)

    override val transportName: String = "USB OTG (${device.productName ?: "PlutoSky"})"
    override val controlPipe: IiodPipe
    override val dataPipe: IiodPipe
    override val sharesDataPipeWithControl: Boolean

    init {
        val iface = findIioInterface(device)
            ?: throw IOException("No IIO USB interface found on ${device.deviceName}")
        val conn = usbManager.openDevice(device)
            ?: throw IOException("Unable to open USB device ${device.deviceName} (permission denied?)")
        if (!conn.claimInterface(iface, true)) {
            conn.close()
            throw IOException("Failed to claim USB IIO interface ${iface.id}")
        }
        connection = conn
        usbInterface = iface

        val couples = ArrayList<Pair<UsbEndpoint, UsbEndpoint>>()
        var i = 0
        while (i + 1 < iface.endpointCount) {
            couples.add(iface.getEndpoint(i) to iface.getEndpoint(i + 1))
            i += 2
        }
        if (couples.isEmpty()) {
            releaseSilently()
            throw IOException("IIO USB interface has no bulk endpoint pairs")
        }

        try {
            resetPipes()
            openPipe(0)
            openedPipeIds.add(0)
            controlPipe = UsbIiodPipe(connection, couples[0].first, couples[0].second)

            if (couples.size >= 2) {
                openPipe(1)
                openedPipeIds.add(1)
                dataPipe = UsbIiodPipe(connection, couples[1].first, couples[1].second)
                sharesDataPipeWithControl = false
            } else {
                dataPipe = controlPipe
                sharesDataPipeWithControl = true
            }
        } catch (e: Exception) {
            close()
            throw e
        }
    }

    private fun resetPipes() {
        val rc = connection.controlTransfer(
            VENDOR_IFACE_OUT,
            IIO_USD_CMD_RESET_PIPES,
            0,
            usbInterface.id,
            null,
            0,
            PIPE_CTRL_TIMEOUT_MS,
        )
        if (rc < 0) throw IOException("USB RESET_PIPES failed ($rc)")
    }

    private fun openPipe(pipeId: Int) {
        val rc = connection.controlTransfer(
            VENDOR_IFACE_OUT,
            IIO_USD_CMD_OPEN_PIPE,
            pipeId,
            usbInterface.id,
            null,
            0,
            PIPE_CTRL_TIMEOUT_MS,
        )
        if (rc < 0) throw IOException("USB OPEN_PIPE($pipeId) failed ($rc)")
    }

    private fun closePipeSilently(pipeId: Int) {
        try {
            connection.controlTransfer(
                VENDOR_IFACE_OUT,
                IIO_USD_CMD_CLOSE_PIPE,
                pipeId,
                usbInterface.id,
                null,
                0,
                PIPE_CTRL_TIMEOUT_MS,
            )
        } catch (_: Exception) {
        }
    }

    private fun releaseSilently() {
        try {
            connection.releaseInterface(usbInterface)
        } catch (_: Exception) {
        }
        try {
            connection.close()
        } catch (_: Exception) {
        }
    }

    override fun close() {
        for (pipeId in openedPipeIds.reversed()) {
            closePipeSilently(pipeId)
        }
        openedPipeIds.clear()
        releaseSilently()
    }

    private class UsbIiodPipe(
        private val conn: UsbDeviceConnection,
        private val epIn: UsbEndpoint,
        private val epOut: UsbEndpoint,
    ) : BufferedIiodPipe(USB_CHUNK_BYTES) {
        private val writeScratch = ByteArray(USB_CHUNK_BYTES)

        override fun writeAll(data: ByteArray, offset: Int, length: Int) {
            require(offset >= 0 && length >= 0 && offset <= data.size - length) {
                "Invalid writeAll range: offset=$offset length=$length dataSize=${data.size}"
            }
            var pos = offset
            var remaining = length
            while (remaining > 0) {
                val chunkLen = minOf(remaining, USB_CHUNK_BYTES)
                val sent = if (pos == 0 && chunkLen == data.size) {
                    conn.bulkTransfer(epOut, data, chunkLen, BULK_TIMEOUT_MS)
                } else {
                    System.arraycopy(data, pos, writeScratch, 0, chunkLen)
                    conn.bulkTransfer(epOut, writeScratch, chunkLen, BULK_TIMEOUT_MS)
                }
                if (sent <= 0) {
                    throw IOException("USB bulk OUT failed ($sent)")
                }
                pos += sent
                remaining -= sent
            }
        }

        override fun readChunk(dest: ByteArray): Int {
            val n = conn.bulkTransfer(epIn, dest, dest.size, BULK_TIMEOUT_MS)
            if (n <= 0) throw IOException("USB bulk IN failed or timed out ($n)")
            return n
        }

        override fun close() {
            // Pipe lifecycle is managed by UsbIiodTransport.
        }
    }

    companion object {
        const val PLUTO_VID = 0x0456
        const val PLUTO_PID = 0xB673

        private const val VENDOR_IFACE_OUT = 0x41 // LIBUSB_REQUEST_TYPE_VENDOR | LIBUSB_RECIPIENT_INTERFACE
        private const val IIO_USD_CMD_RESET_PIPES = 0
        private const val IIO_USD_CMD_OPEN_PIPE = 1
        private const val IIO_USD_CMD_CLOSE_PIPE = 2
        private const val PIPE_CTRL_TIMEOUT_MS = 1000
        private const val BULK_TIMEOUT_MS = 5000
        private const val USB_CHUNK_BYTES = 16384

        fun findPlutoDevice(usbManager: UsbManager): UsbDevice? {
            val devices = usbManager.deviceList.values
            for (dev in devices) {
                if (findIioInterface(dev) != null) return dev
            }
            for (dev in devices) {
                if (dev.vendorId == PLUTO_VID && dev.productId == PLUTO_PID) return dev
            }
            return null
        }

        fun findIioInterface(device: UsbDevice): UsbInterface? {
            for (i in 0 until device.interfaceCount) {
                val iface = device.getInterface(i)
                if (iface.name == "IIO" && hasValidBulkPairs(iface)) return iface
            }
            if (device.vendorId == PLUTO_VID) {
                for (i in 0 until device.interfaceCount) {
                    val iface = device.getInterface(i)
                    if (iface.interfaceClass == UsbConstants.USB_CLASS_VENDOR_SPEC &&
                        hasValidBulkPairs(iface)
                    ) {
                        return iface
                    }
                }
            }
            return null
        }

        private fun hasValidBulkPairs(iface: UsbInterface): Boolean {
            val eps = iface.endpointCount
            if (eps < 2 || eps % 2 != 0) return false
            var i = 0
            while (i < eps) {
                val epIn = iface.getEndpoint(i)
                val epOut = iface.getEndpoint(i + 1)
                if (epIn.type != UsbConstants.USB_ENDPOINT_XFER_BULK ||
                    epIn.direction != UsbConstants.USB_DIR_IN
                ) {
                    return false
                }
                if (epOut.type != UsbConstants.USB_ENDPOINT_XFER_BULK ||
                    epOut.direction != UsbConstants.USB_DIR_OUT
                ) {
                    return false
                }
                i += 2
            }
            return true
        }
    }
}
