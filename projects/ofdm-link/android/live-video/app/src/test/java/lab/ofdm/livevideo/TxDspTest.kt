package lab.ofdm.livevideo

import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.sqrt
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TxDspTest {
    @Test
    fun wirePacketLayoutAndCrcMatchProtocol() {
        val payload = ByteArray(100) { i -> (i * 7).toByte() }
        val pkt = WireProtocol.packet(
            kind = WireProtocol.KIND_VIDEO,
            session = 0x11223344,
            sequence = 9,
            index = 1,
            count = 3,
            payload = payload,
        )
        assertEquals(WireProtocol.WIRE_SIZE, pkt.size)
        assertArrayEquals(WireProtocol.SYNC, pkt.copyOfRange(0, 8))

        val buf = ByteBuffer.wrap(pkt).order(ByteOrder.BIG_ENDIAN)
        buf.position(8)
        assertEquals(1, buf.get().toInt() and 0xFF)
        assertEquals(1, buf.get().toInt() and 0xFF)
        assertEquals(100, buf.getShort().toInt() and 0xFFFF)
        assertEquals(0x11223344, buf.int)
        assertEquals(9, buf.int)
        assertEquals(1, buf.getShort().toInt() and 0xFFFF)
        assertEquals(3, buf.getShort().toInt() and 0xFFFF)

        val expectedCrc = WireProtocol.crc32(pkt, 8, WireProtocol.HEADER_SIZE + WireProtocol.PAYLOAD_SIZE)
        val actualCrc = ByteBuffer.wrap(pkt, pkt.size - 4, 4).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xFFFFFFFFL
        assertEquals(expectedCrc, actualCrc)
    }

    @Test
    fun splitUnitReassemblesExactJpegAndPassesStartGate() {
        val fakeJpeg = ByteArray(4000) { i -> ((i * 37) and 0xFF).toByte() }
        fakeJpeg[0] = 0xFF.toByte()
        fakeJpeg[1] = 0xD8.toByte()
        fakeJpeg[fakeJpeg.size - 2] = 0xFF.toByte()
        fakeJpeg[fakeJpeg.size - 1] = 0xD9.toByte()

        val pkts = WireProtocol.splitUnit(fakeJpeg, session = 0x12345678, sequence = 42)
        assertEquals(6, pkts.size)

        val reassembled = ByteArrayOutputStream()
        for ((idx, pkt) in pkts.withIndex()) {
            assertEquals(WireProtocol.WIRE_SIZE, pkt.size)
            val buf = ByteBuffer.wrap(pkt).order(ByteOrder.BIG_ENDIAN)
            buf.position(10)
            val size = buf.getShort().toInt() and 0xFFFF
            val session = buf.int
            val seq = buf.int
            val partIdx = buf.getShort().toInt() and 0xFFFF
            val count = buf.getShort().toInt() and 0xFFFF
            assertEquals(0x12345678, session)
            assertEquals(42, seq)
            assertEquals(idx, partIdx)
            assertEquals(6, count)
            reassembled.write(pkt, 24, size)
        }

        val unit = reassembled.toByteArray()
        assertEquals(4 + fakeJpeg.size, unit.size)
        val unitCrc = ByteBuffer.wrap(unit, 0, 4).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xFFFFFFFFL
        assertEquals(WireProtocol.crc32(fakeJpeg), unitCrc)
        assertArrayEquals(fakeJpeg, unit.copyOfRange(4, unit.size))
        assertTrue(WireProtocol.startGateValid(fps = 8, maxFrameBytes = 10000, bitRate = 1_024_000))
    }

    @Test
    fun rrcTapsAndQpskModulatorProduceValidIqBuffer() {
        val taps = QpskRrcModulator.buildRrcTaps()
        assertEquals(45, taps.size)
        val sum = taps.sum()
        assertTrue("Expected tap sum ~4.0, got $sum", abs(sum - 4.0f) < 1e-4f)
        for (i in 0 until 22) {
            assertTrue("Taps should be symmetric", abs(taps[i] - taps[44 - i]) < 1e-6f)
        }

        val mod = QpskRrcModulator()
        val wire = ByteArray(2048) { i -> ((i * 73 + 19) and 0xFF).toByte() }
        val outIq = ByteArray(2048 * QpskRrcModulator.BYTES_OUT_PER_WIRE_BYTE)
        val written = mod.modulate(wire, 0, wire.size, outIq, 0)
        assertEquals(131072, written)

        val bb = ByteBuffer.wrap(outIq).order(ByteOrder.LITTLE_ENDIAN)
        var sumSq = 0.0
        val numSamples = written / 4
        for (i in 0 until numSamples) {
            val sI = bb.short.toDouble()
            val sQ = bb.short.toDouble()
            sumSq += sI * sI + sQ * sQ
        }
        val rms = sqrt(sumSq / numSamples)
        assertTrue("Expected RMS in [16000, 26000], got $rms", rms in 16000.0..26000.0)
    }

    @Test
    fun parseContextXmlAndBuildFirConfig() {
        val xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <context name="local" version-major="0" version-minor="25" version-git="v0.25">
              <context-attribute name="hw_model" value="Analog Devices PlutoSDR Rev.C (Z7020-AD9361)" />
              <context-attribute name="fw_version" value="v0.38" />
              <device id="iio:device0" name="ad9361-phy" />
              <device id="iio:device2" name="cf-ad9361-dds-core-lpc" />
            </context>
        """.trimIndent()
        val info = PlutoIioClient.parseContextXml(xml)
        assertEquals("Analog Devices PlutoSDR Rev.C (Z7020-AD9361)", info.hwModel)
        assertEquals("v0.38", info.fwVersion)
        assertEquals("iio:device0", info.phyDeviceId)
        assertEquals("iio:device2", info.ddsDeviceId)

        val fir = PlutoIioClient.buildFir128x4Config()
        val lines = fir.trimEnd('\n').split('\n')
        assertEquals("RX 3 GAIN -6 DEC 4", lines[0])
        assertEquals("TX 3 GAIN 0 INT 4", lines[1])
        assertEquals(130, lines.size)
    }

    @Test
    fun exportCrossValidationStreamIfRequested() {
        val outPath = System.getenv("EXPORT_KOTLIN_IQ_PATH") ?: return
        val fakeJpeg = ByteArray(4000) { i -> ((i * 37 + 11) and 0xFF).toByte() }
        fakeJpeg[0] = 0xFF.toByte()
        fakeJpeg[1] = 0xD8.toByte()
        fakeJpeg[fakeJpeg.size - 2] = 0xFF.toByte()
        fakeJpeg[fakeJpeg.size - 1] = 0xD9.toByte()

        val session = 0x55AA1234
        val idle = WireProtocol.idlePacket(session)
        val wireOut = ByteArrayOutputStream()
        repeat(35) { wireOut.write(idle) }
        for (pkt in WireProtocol.splitUnit(fakeJpeg, session, sequence = 1)) {
            wireOut.write(pkt)
        }
        repeat(20) { wireOut.write(idle) }

        val wireBytes = wireOut.toByteArray()
        val mod = QpskRrcModulator()
        val iq = ByteArray(wireBytes.size * QpskRrcModulator.BYTES_OUT_PER_WIRE_BYTE)
        mod.modulate(wireBytes, 0, wireBytes.size, iq, 0)
        File(outPath).writeBytes(iq)
    }
}
