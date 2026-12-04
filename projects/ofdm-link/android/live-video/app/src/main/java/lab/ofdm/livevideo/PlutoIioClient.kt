package lab.ofdm.livevideo

import java.io.Closeable
import java.io.IOException
import java.io.StringReader
import java.util.Locale
import javax.xml.XMLConstants
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element
import org.xml.sax.InputSource

data class PlutoContextInfo(
    val hwModel: String,
    val fwVersion: String,
    val phyDeviceId: String,
    val ddsDeviceId: String,
)

/**
 * Lightweight libiio v0.25 iiod protocol client speaking identically over TCP (:30431)
 * and USB IIOUSBD pipes.
 */
class PlutoIioClient(
    private val conn: IiodConnection,
) : Closeable {
    private val controlLock = Any()
    private val dataLock = if (conn.sharesDataPipeWithControl) controlLock else Any()

    lateinit var info: PlutoContextInfo
        private set

    fun initialize(): PlutoContextInfo {
        val xml = synchronized(controlLock) {
            execReadPayload(conn.controlPipe, "PRINT\r\n")
        }
        info = parseContextXml(xml)
        return info
    }

    fun configureTx(
        freqHz: Long,
        sampleRateHz: Long = 2_048_000L,
        rfBandwidthHz: Long = 614_400L,
        txAttenuationDb: Double = 10.0,
    ) {
        val phy = info.phyDeviceId
        synchronized(controlLock) {
            val firEnabled = runCatching {
                readChannelAttr(phy, output = true, chId = "voltage0", attr = "filter_fir_en")
            }.getOrDefault("0")

            if (firEnabled != "1") {
                load128x4FirAndEnable(phy)
            } else {
                // Ensure the 2.048 MSPS sample rate can be written; load 4x FIR if rejected.
                try {
                    writeChannelAttr(phy, output = true, chId = "voltage0", attr = "sampling_frequency", value = sampleRateHz.toString())
                } catch (_: IOException) {
                    load128x4FirAndEnable(phy)
                }
            }

            writeChannelAttr(phy, output = true, chId = "voltage0", attr = "sampling_frequency", value = sampleRateHz.toString())
            writeChannelAttr(phy, output = true, chId = "voltage0", attr = "rf_bandwidth", value = rfBandwidthHz.toString())
            writeChannelAttr(phy, output = true, chId = "altvoltage1", attr = "powerdown", value = "0")
            writeChannelAttr(phy, output = true, chId = "altvoltage1", attr = "frequency", value = freqHz.toString())
            writeChannelAttr(phy, output = true, chId = "voltage0", attr = "rf_port_select", value = "A")
            writeTxAttenuationLocked(phy, txAttenuationDb)
        }
    }

    fun setTxAttenuation(txAttenuationDb: Double) {
        synchronized(controlLock) {
            writeTxAttenuationLocked(info.phyDeviceId, txAttenuationDb)
        }
    }

    private fun writeTxAttenuationLocked(phy: String, txAttenuationDb: Double) {
        val clamped = txAttenuationDb.coerceIn(0.0, 89.75)
        val formatted = String.format(Locale.US, "%.6f", -clamped)
        writeChannelAttr(phy, output = true, chId = "voltage0", attr = "hardwaregain", value = formatted)
    }

    private fun load128x4FirAndEnable(phy: String) {
        val firConfig = buildFir128x4Config()
        writeDeviceAttr(phy, "filter_fir_config", firConfig)
        writeChannelAttr(phy, output = true, chId = "voltage0", attr = "sampling_frequency", value = "3000000")
        try {
            writeDeviceAttr(phy, "in_out_voltage_filter_fir_en", "1")
        } catch (_: IOException) {
            writeChannelAttr(phy, output = true, chId = "voltage0", attr = "filter_fir_en", value = "1")
        }
    }

    fun openTxBuffer(samplesCount: Int = DEFAULT_BUFFER_SAMPLES, maskHex: String = TX1_IQ_MASK) {
        require(samplesCount > 0) { "samplesCount must be positive: $samplesCount" }
        val dds = info.ddsDeviceId
        synchronized(dataLock) {
            val status = execInteger(conn.dataPipe, "OPEN $dds $samplesCount $maskHex\r\n")
            if (status < 0) throw IOException("OPEN $dds failed with iiod status $status")
        }
    }

    fun writeTxBuffer(iqBytes: ByteArray, length: Int = iqBytes.size) {
        require(length in 0..iqBytes.size) { "Invalid TX buffer length $length for ${iqBytes.size} bytes" }
        val dds = info.ddsDeviceId
        synchronized(dataLock) {
            val pipe = conn.dataPipe
            pipe.writeAll("WRITEBUF $dds $length\r\n".toByteArray(Charsets.US_ASCII))
            val ready = parseIiodInt(pipe.readLine(), "WRITEBUF $dds ready")
            if (ready < 0) throw IOException("WRITEBUF $dds ready failed with status $ready")
            pipe.writeAll(iqBytes, 0, length)
            val written = parseIiodInt(pipe.readLine(), "WRITEBUF $dds commit")
            if (written < 0) throw IOException("WRITEBUF $dds commit failed with status $written")
        }
    }

    fun closeTxBuffer() {
        val dds = info.ddsDeviceId
        synchronized(dataLock) {
            runCatching {
                execInteger(conn.dataPipe, "CLOSE $dds\r\n")
            }
        }
    }

    private fun readChannelAttr(devId: String, output: Boolean, chId: String, attr: String): String {
        val dir = if (output) "OUTPUT" else "INPUT"
        return execReadPayload(conn.controlPipe, "READ $devId $dir $chId $attr\r\n")
            .trimEnd('\u0000', '\r', '\n', ' ')
    }

    private fun writeChannelAttr(devId: String, output: Boolean, chId: String, attr: String, value: String) {
        val dir = if (output) "OUTPUT" else "INPUT"
        val payload = value.toByteArray(Charsets.US_ASCII)
        val cmd = "WRITE $devId $dir $chId $attr ${payload.size}\r\n"
        val status = execWritePayload(conn.controlPipe, cmd, payload)
        if (status < 0) throw IOException("WRITE $devId $dir $chId $attr='$value' failed ($status)")
    }

    private fun writeDeviceAttr(devId: String, attr: String, value: String) {
        val payload = value.toByteArray(Charsets.US_ASCII)
        val cmd = "WRITE $devId $attr ${payload.size}\r\n"
        val status = execWritePayload(conn.controlPipe, cmd, payload)
        if (status < 0) throw IOException("WRITE $devId $attr failed ($status)")
    }

    private fun execInteger(pipe: IiodPipe, cmd: String): Int {
        pipe.writeAll(cmd.toByteArray(Charsets.US_ASCII))
        return parseIiodInt(pipe.readLine(), cmd.trim())
    }

    private fun execReadPayload(pipe: IiodPipe, cmd: String): String =
        readBoundedPayload(pipe, cmd, MAX_READ_PAYLOAD_BYTES)

    private fun execWritePayload(pipe: IiodPipe, cmd: String, payload: ByteArray): Int {
        pipe.writeAll(cmd.toByteArray(Charsets.US_ASCII))
        pipe.writeAll(payload, 0, payload.size)
        return parseIiodInt(pipe.readLine(), cmd.trim())
    }

    override fun close() {
        conn.close()
    }

    companion object {
        const val DEFAULT_BUFFER_SAMPLES = 32768
        const val TX1_IQ_MASK = "00000003" // cf-ad9361-dds-core-lpc voltage0 + voltage1

        /**
         * Upper bound on an iiod READ/PRINT payload allocation (1 MiB).
         * PRINT returns PlutoSky IIO context XML (a few KiB) and READ returns
         * small attribute strings, so 1 MiB prevents OOM on corrupt lengths.
         */
        const val MAX_READ_PAYLOAD_BYTES = 1024 * 1024

        internal fun parseIiodInt(raw: String, context: String): Int {
            val trimmed = raw.trim()
            return trimmed.toIntOrNull()
                ?: throw IOException("Malformed iiod integer for '$context': '$trimmed'")
        }

        internal fun readBoundedPayload(
            pipe: IiodPipe,
            cmd: String,
            maxBytes: Int = MAX_READ_PAYLOAD_BYTES,
        ): String {
            require(maxBytes >= 0) { "maxBytes must be non-negative: $maxBytes" }
            pipe.writeAll(cmd.toByteArray(Charsets.US_ASCII))
            val len = parseIiodInt(pipe.readLine(), cmd.trim())
            if (len < 0) throw IOException("iiod '${cmd.trim()}' failed with status $len")
            if (len > maxBytes) {
                throw IOException(
                    "iiod '${cmd.trim()}' payload length $len exceeds max $maxBytes bytes"
                )
            }
            if (len == 0) return ""
            val buf = ByteArray(len)
            pipe.readExact(buf, 0, len)
            // Consume the trailing '\n' emitted by iiod after READ and PRINT payloads.
            val nl = ByteArray(1)
            pipe.readExact(nl, 0, 1)
            return String(buf, Charsets.UTF_8)
        }

        // Official ADI AD9361 128-tap 4x FIR coefficients for <= 2.083 MSPS (libad9361-iio).
        private val FIR_128_4 = intArrayOf(
            -15, -27, -23, -6, 17, 33, 31, 9, -23, -47, -45, -13, 34, 69, 67, 21,
            -49, -102, -99, -32, 69, 146, 143, 48, -96, -204, -200, -69, 129, 278, 275, 97,
            -170, -372, -371, -135, 222, 494, 497, 187, -288, -654, -665, -258, 376, 875, 902, 363,
            -500, -1201, -1265, -530, 699, 1748, 1906, 845, -1089, -2922, -3424, -1697, 2326, 7714, 12821, 15921,
            15921, 12821, 7714, 2326, -1697, -3424, -2922, -1089, 845, 1906, 1748, 699, -530, -1265, -1201, -500,
            363, 902, 875, 376, -258, -665, -654, -288, 187, 497, 494, 222, -135, -371, -372, -170,
            97, 275, 278, 129, -69, -200, -204, -96, 48, 143, 146, 69, -32, -99, -102, -49,
            21, 67, 69, 34, -13, -45, -47, -23, 9, 31, 33, 17, -6, -23, -27, -15,
        )

        fun buildFir128x4Config(): String {
            val sb = StringBuilder(1600)
            sb.append("RX 3 GAIN -6 DEC 4\n")
            sb.append("TX 3 GAIN 0 INT 4\n")
            for (t in FIR_128_4) {
                sb.append(t).append(',').append(t).append('\n')
            }
            sb.append('\n')
            return sb.toString()
        }

        fun parseContextXml(xml: String): PlutoContextInfo {
            val factory = DocumentBuilderFactory.newInstance().apply {
                runCatching { setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true) }
                runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
                runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
                runCatching { setFeature("http://xml.org/sax/features/external-parameter-entities", false) }
                runCatching { isXIncludeAware = false }
                runCatching { isExpandEntityReferences = false }
            }
            val doc = factory.newDocumentBuilder().parse(InputSource(StringReader(xml)))
            var hwModel = "PlutoSDR"
            var fwVersion = "unknown"
            var phyId: String? = null
            var ddsId: String? = null

            val attrs = doc.getElementsByTagName("context-attribute")
            for (i in 0 until attrs.length) {
                val el = attrs.item(i) as? Element ?: continue
                when (el.getAttribute("name")) {
                    "hw_model" -> hwModel = el.getAttribute("value").ifBlank { hwModel }
                    "fw_version" -> fwVersion = el.getAttribute("value").ifBlank { fwVersion }
                }
            }

            val devs = doc.getElementsByTagName("device")
            for (i in 0 until devs.length) {
                val el = devs.item(i) as? Element ?: continue
                val name = el.getAttribute("name")
                val id = el.getAttribute("id")
                when (name) {
                    "ad9361-phy" -> phyId = id
                    "cf-ad9361-dds-core-lpc" -> ddsId = id
                }
            }

            if (phyId.isNullOrBlank() || ddsId.isNullOrBlank()) {
                throw IOException("PlutoSky IIO devices missing in XML (phy=$phyId, dds=$ddsId)")
            }
            return PlutoContextInfo(
                hwModel = hwModel,
                fwVersion = fwVersion,
                phyDeviceId = phyId,
                ddsDeviceId = ddsId,
            )
        }
    }
}
