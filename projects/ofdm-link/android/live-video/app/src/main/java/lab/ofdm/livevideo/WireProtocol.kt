package lab.ofdm.livevideo

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Random
import java.util.zip.CRC32
import kotlin.math.ceil

/**
 * Version 1 live JPEG video wire protocol, matching
 * projects/ofdm-link/rf-demos/qpsk-live-video/TX/video_source_block.py.
 */
object WireProtocol {
    val SYNC: ByteArray = byteArrayOf(
        0xAC.toByte(),
        0xDD.toByte(),
        0xA4.toByte(),
        0xE2.toByte(),
        0xF2.toByte(),
        0x8C.toByte(),
        0x20.toByte(),
        0xFC.toByte(),
    )

    const val VERSION = 1
    const val KIND_IDLE = 0
    const val KIND_VIDEO = 1
    const val HEADER_SIZE = 16
    const val PAYLOAD_SIZE = 768
    const val CRC_SIZE = 4
    const val WIRE_SIZE = 8 + HEADER_SIZE + PAYLOAD_SIZE + CRC_SIZE // 796 bytes
    const val MAX_UNIT = 256 * 1024
    const val MAX_PARTS = (MAX_UNIT + 4 + PAYLOAD_SIZE - 1) / PAYLOAD_SIZE

    val IDLE_PAYLOAD: ByteArray = ByteArray(PAYLOAD_SIZE).also { buf ->
        Random(1407L).nextBytes(buf)
    }

    fun crc32(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Long {
        require(offset >= 0 && length >= 0 && offset <= data.size - length) {
            "Invalid crc32 range: offset=$offset length=$length dataSize=${data.size}"
        }
        val crc = CRC32()
        crc.update(data, offset, length)
        return crc.value and 0xFFFFFFFFL
    }

    fun packet(
        kind: Int,
        session: Int,
        sequence: Int,
        index: Int,
        count: Int,
        payload: ByteArray,
        payloadOffset: Int = 0,
        payloadLength: Int = payload.size - payloadOffset,
    ): ByteArray {
        require(payloadLength in 0..PAYLOAD_SIZE) { "Payload too large: $payloadLength" }
        require(payloadOffset >= 0 && payloadOffset <= payload.size - payloadLength) {
            "Invalid payload slice: offset=$payloadOffset length=$payloadLength size=${payload.size}"
        }
        val out = ByteArray(WIRE_SIZE)
        System.arraycopy(SYNC, 0, out, 0, SYNC.size)

        val buf = ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN)
        buf.position(SYNC.size)
        buf.put(VERSION.toByte())
        buf.put(kind.toByte())
        buf.putShort(payloadLength.toShort())
        buf.putInt(session)
        buf.putInt(sequence)
        buf.putShort(index.toShort())
        buf.putShort(count.toShort())

        System.arraycopy(payload, payloadOffset, out, SYNC.size + HEADER_SIZE, payloadLength)
        val crc = crc32(out, SYNC.size, HEADER_SIZE + PAYLOAD_SIZE)
        buf.position(WIRE_SIZE - CRC_SIZE)
        buf.putInt(crc.toInt())
        return out
    }

    fun idlePacket(session: Int): ByteArray =
        packet(
            kind = KIND_IDLE,
            session = session,
            sequence = 0,
            index = 0,
            count = 1,
            payload = IDLE_PAYLOAD,
            payloadOffset = 0,
            payloadLength = PAYLOAD_SIZE,
        )

    fun splitUnit(jpeg: ByteArray, session: Int, sequence: Int): List<ByteArray> {
        require(jpeg.isNotEmpty() && jpeg.size <= MAX_UNIT) {
            "Invalid compressed frame size: ${jpeg.size}"
        }
        val unit = ByteArray(4 + jpeg.size)
        ByteBuffer.wrap(unit).order(ByteOrder.BIG_ENDIAN).putInt(crc32(jpeg).toInt())
        System.arraycopy(jpeg, 0, unit, 4, jpeg.size)

        val count = (unit.size + PAYLOAD_SIZE - 1) / PAYLOAD_SIZE
        val packets = ArrayList<ByteArray>(count)
        for (i in 0 until count) {
            val off = i * PAYLOAD_SIZE
            val len = minOf(PAYLOAD_SIZE, unit.size - off)
            packets.add(
                packet(
                    kind = KIND_VIDEO,
                    session = session,
                    sequence = sequence,
                    index = i,
                    count = count,
                    payload = unit,
                    payloadOffset = off,
                    payloadLength = len,
                )
            )
        }
        return packets
    }

    fun startGateValid(fps: Int, maxFrameBytes: Int, bitRate: Int): Boolean {
        val packetsPerFrame = ceil((maxFrameBytes + 4.0) / PAYLOAD_SIZE).toInt()
        val requiredBps = fps.toDouble() * packetsPerFrame * WIRE_SIZE * 8.0
        return requiredBps <= 0.85 * bitRate.toDouble()
    }
}
