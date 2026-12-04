package lab.ofdm.livevideo

import java.io.ByteArrayOutputStream
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class IiodBoundsTest {
    private class ScriptedIiodPipe(
        private val lines: ArrayDeque<String>,
        private val payloadBytes: ByteArray = ByteArray(0),
    ) : IiodPipe {
        val written = ByteArrayOutputStream()
        var readExactCalls = 0
        private var payloadPos = 0

        override fun writeAll(data: ByteArray, offset: Int, length: Int) {
            written.write(data, offset, length)
        }

        override fun readExact(dest: ByteArray, offset: Int, length: Int) {
            readExactCalls += 1
            require(offset >= 0 && length >= 0 && offset <= dest.size - length)
            if (payloadPos + length > payloadBytes.size) {
                throw IOException("Unexpected readExact past scripted payload")
            }
            System.arraycopy(payloadBytes, payloadPos, dest, offset, length)
            payloadPos += length
        }

        override fun readLine(): String =
            if (lines.isEmpty()) throw IOException("No more scripted lines") else lines.removeFirst()

        override fun close() {}
    }

    private class ChunkedBufferedPipe(
        private val chunks: List<ByteArray>,
        bufSize: Int = 8,
        maxLineBytes: Int = BufferedIiodPipe.MAX_LINE_BYTES,
    ) : BufferedIiodPipe(bufSize, maxLineBytes) {
        private var idx = 0

        override fun readChunk(dest: ByteArray): Int {
            if (idx >= chunks.size) return -1
            val src = chunks[idx++]
            val n = minOf(src.size, dest.size)
            System.arraycopy(src, 0, dest, 0, n)
            return n
        }

        override fun writeAll(data: ByteArray, offset: Int, length: Int) {}
        override fun close() {}
    }

    @Test
    fun boundedPayloadAcceptsValidXmlAndZeroLength() {
        val xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <context name="local">
              <context-attribute name="hw_model" value="PlutoSky 7020 (clg400)" />
              <context-attribute name="fw_version" value="v0.38" />
              <device id="iio:device0" name="ad9361-phy" />
              <device id="iio:device2" name="cf-ad9361-dds-core-lpc" />
            </context>
        """.trimIndent()
        val xmlBytes = (xml + "\n").toByteArray(Charsets.UTF_8)
        val pipe = ScriptedIiodPipe(ArrayDeque(listOf((xmlBytes.size - 1).toString())), xmlBytes)
        val conn = object : IiodConnection {
            override val transportName = "test"
            override val controlPipe = pipe
            override val dataPipe = pipe
            override val sharesDataPipeWithControl = true
            override fun close() {}
        }

        val info = PlutoIioClient(conn).initialize()
        assertEquals("PlutoSky 7020 (clg400)", info.hwModel)
        assertEquals("v0.38", info.fwVersion)

        val emptyPipe = ScriptedIiodPipe(ArrayDeque(listOf("0")))
        assertEquals("", PlutoIioClient.readBoundedPayload(emptyPipe, "READ dev attr\r\n"))
        assertEquals(0, emptyPipe.readExactCalls)
    }

    @Test
    fun boundedPayloadRejectsNegativeMalformedAndOversizedLengths() {
        for (badLen in listOf("-22", "-1", "abc", "", (PlutoIioClient.MAX_READ_PAYLOAD_BYTES + 1).toString(), Int.MAX_VALUE.toString())) {
            val pipe = ScriptedIiodPipe(ArrayDeque(listOf(badLen)))
            try {
                PlutoIioClient.readBoundedPayload(pipe, "PRINT\r\n")
                fail("Expected IOException for length '$badLen'")
            } catch (e: IOException) {
                assertEquals("readExact must not run on rejected length '$badLen'", 0, pipe.readExactCalls)
            }
        }
    }

    @Test
    fun bufferedPipeBoundsLineLengthAndReadExactRange() {
        val okPipe = ChunkedBufferedPipe(
            chunks = listOf(
                "123".toByteArray(Charsets.US_ASCII),
                "4\r\n".toByteArray(Charsets.US_ASCII),
            ),
            bufSize = 8,
            maxLineBytes = 16,
        )
        assertEquals("1234", okPipe.readLine())

        val overflowPipe = ChunkedBufferedPipe(
            chunks = listOf(
                "abcdefgh".toByteArray(Charsets.US_ASCII),
                "ijklmnop\n".toByteArray(Charsets.US_ASCII),
            ),
            bufSize = 8,
            maxLineBytes = 10,
        )
        try {
            overflowPipe.readLine()
            fail("Expected IOException for oversized line")
        } catch (e: IOException) {
            assertTrue(e.message?.contains("exceeds max") == true)
        }

        val dest = ByteArray(4)
        for ((off, len) in listOf(-1 to 1, 0 to -1, 2 to 3, 4 to 1)) {
            try {
                okPipe.readExact(dest, off, len)
                fail("Expected IllegalArgumentException for offset=$off length=$len")
            } catch (_: IllegalArgumentException) {
            }
        }
    }

    @Test
    fun wireProtocolRejectsInvalidOffsets() {
        val data = ByteArray(16)
        try {
            WireProtocol.crc32(data, offset = 12, length = 8)
            fail("Expected IllegalArgumentException for out-of-bounds crc32 slice")
        } catch (_: IllegalArgumentException) {
        }

        try {
            WireProtocol.packet(
                kind = WireProtocol.KIND_VIDEO,
                session = 1,
                sequence = 1,
                index = 0,
                count = 1,
                payload = data,
                payloadOffset = 10,
                payloadLength = 10,
            )
            fail("Expected IllegalArgumentException for out-of-bounds packet payload slice")
        } catch (_: IllegalArgumentException) {
        }
    }
}
