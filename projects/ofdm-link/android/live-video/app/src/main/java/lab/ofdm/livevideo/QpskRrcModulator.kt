package lab.ofdm.livevideo

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Stateful differential QPSK + 45-tap polyphase RRC modulator matching GNU Radio
 * digital.generic_mod(constellation_rect(..., [0, 1, 2, 3]), differential=True, sps=4, excess_bw=0.35).
 *
 * Output is little-endian interleaved int16 (I, Q) ready for PlutoSky AD9361 TX DMA.
 * 2048 input wire bytes -> 8192 symbols -> 32768 complex samples -> 131072 output bytes.
 */
class QpskRrcModulator(
    private val dacScale: Float = DEFAULT_DAC_SCALE,
) {
    private val taps: FloatArray = buildRrcTaps(SPS, ALPHA, NTAPS)

    // Polyphase sub-filters for phases 0..3; phase 0 has 12 taps, phases 1..3 have 11 taps.
    private val polyTaps: Array<FloatArray> = Array(SPS) { p ->
        val count = (NTAPS - 1 - p) / SPS + 1
        FloatArray(count) { m -> taps[p + m * SPS] }
    }

    // Power-of-two ring buffer holding at least 12 recent complex symbols.
    private val histI = FloatArray(RING_SIZE)
    private val histQ = FloatArray(RING_SIZE)
    private var head = 0
    private var diffState = 0

    fun reset() {
        histI.fill(0f)
        histQ.fill(0f)
        head = 0
        diffState = 0
    }

    fun getTapsCopy(): FloatArray = taps.copyOf()

    /**
     * Modulate [length] wire bytes from [input] starting at [inOffset] into
     * [outIq] starting at [outOffset]. [outIq] must hold at least length * 64 bytes.
     * Returns the number of bytes written (length * 64).
     */
    fun modulate(
        input: ByteArray,
        inOffset: Int = 0,
        length: Int = input.size - inOffset,
        outIq: ByteArray,
        outOffset: Int = 0,
    ): Int {
        val outBytes = length * BYTES_OUT_PER_WIRE_BYTE
        require(inOffset >= 0 && length >= 0 && inOffset + length <= input.size)
        require(outOffset >= 0 && outOffset + outBytes <= outIq.size)

        var o = outOffset
        val p0 = polyTaps[0]
        val p1 = polyTaps[1]
        val p2 = polyTaps[2]
        val p3 = polyTaps[3]

        for (idx in inOffset until inOffset + length) {
            val b = input[idx].toInt() and 0xFF
            var shift = 6
            while (shift >= 0) {
                val sym = (b ushr shift) and 0x03
                diffState = (diffState + sym) and 0x03

                val h = head
                histI[h] = CONST_I[diffState]
                histQ[h] = CONST_Q[diffState]

                o = emitPhase(p0, h, outIq, o)
                o = emitPhase(p1, h, outIq, o)
                o = emitPhase(p2, h, outIq, o)
                o = emitPhase(p3, h, outIq, o)

                head = (h + 1) and RING_MASK
                shift -= 2
            }
        }
        return outBytes
    }

    private fun emitPhase(subTaps: FloatArray, h: Int, outIq: ByteArray, outPos: Int): Int {
        var accI = 0f
        var accQ = 0f
        for (m in subTaps.indices) {
            val t = subTaps[m]
            val slot = (h - m) and RING_MASK
            accI += histI[slot] * t
            accQ += histQ[slot] * t
        }
        val sI = (accI * dacScale).roundToInt().coerceIn(-32768, 32767)
        val sQ = (accQ * dacScale).roundToInt().coerceIn(-32768, 32767)
        outIq[outPos] = (sI and 0xFF).toByte()
        outIq[outPos + 1] = ((sI ushr 8) and 0xFF).toByte()
        outIq[outPos + 2] = (sQ and 0xFF).toByte()
        outIq[outPos + 3] = ((sQ ushr 8) and 0xFF).toByte()
        return outPos + 4
    }

    companion object {
        const val SPS = 4
        const val ALPHA = 0.35
        const val NTAPS = 45
        const val DEFAULT_DAC_SCALE = 24000.0f
        const val BYTES_OUT_PER_WIRE_BYTE = 64 // 4 syms/byte * 4 samples/sym * 4 bytes/sample

        private const val RING_SIZE = 16
        private const val RING_MASK = RING_SIZE - 1

        private const val INV_SQRT2 = 0.70710678f
        private val CONST_I = floatArrayOf(INV_SQRT2, -INV_SQRT2, -INV_SQRT2, INV_SQRT2)
        private val CONST_Q = floatArrayOf(INV_SQRT2, INV_SQRT2, -INV_SQRT2, -INV_SQRT2)

        fun buildRrcTaps(sps: Int = SPS, alpha: Double = ALPHA, ntaps: Int = NTAPS): FloatArray {
            val half = ntaps / 2
            val raw = DoubleArray(ntaps)
            var sum = 0.0
            for (i in 0 until ntaps) {
                val n = i - half
                val t = n.toDouble() / sps.toDouble()
                val v = when {
                    n == 0 -> 1.0 - alpha + 4.0 * alpha / PI
                    abs(abs(4.0 * alpha * t) - 1.0) < 1e-9 -> {
                        (alpha / sqrt(2.0)) * (
                            (1.0 + 2.0 / PI) * sin(PI / (4.0 * alpha)) +
                                (1.0 - 2.0 / PI) * cos(PI / (4.0 * alpha))
                            )
                    }
                    else -> {
                        val num = sin(PI * t * (1.0 - alpha)) +
                            4.0 * alpha * t * cos(PI * t * (1.0 + alpha))
                        val den = PI * t * (1.0 - (4.0 * alpha * t) * (4.0 * alpha * t))
                        num / den
                    }
                }
                raw[i] = v
                sum += v
            }
            val scale = sps.toDouble() / sum
            return FloatArray(ntaps) { i -> (raw[i] * scale).toFloat() }
        }
    }
}
