package lab.ofdm.livevideo

import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.random.Random

data class TxStats(
    val running: Boolean = false,
    val transport: String = "",
    val boardSummary: String = "",
    val framesSent: Long = 0,
    val txFps: Double = 0.0,
    val lastJpegBytes: Int = 0,
    val videoPackets: Long = 0,
    val idlePackets: Long = 0,
    val videoDutyPct: Double = 0.0,
    val sampleRateMsps: Double = 2.048,
    val error: String? = null,
)

/**
 * Real-time TX engine: takes depth-1 JPEG frames from the camera analyzer, packs Version-1
 * 796-byte wire packets (+ idle fill), modulates differential QPSK + RRC, and streams
 * 32,768-sample (131,072-byte) DMA buffers directly to the PlutoSky AD9361.
 */
class PlutoTxEngine(
    private val openConnection: () -> IiodConnection,
    private val freqHz: Long,
    initialAttenDb: Double,
    private val onStats: (TxStats) -> Unit,
) {
    private val running = AtomicBoolean(false)
    private val latestJpeg = AtomicReference<ByteArray?>(null)
    @Volatile
    private var pendingAttenDb: Double? = null
    @Volatile
    private var currentAttenDb: Double = initialAttenDb

    private var worker: Thread? = null
    private var clientRef: PlutoIioClient? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return
        worker = Thread({ runLoop() }, "pluto-tx").also { it.start() }
    }

    fun offerJpeg(jpeg: ByteArray) {
        if (running.get()) {
            latestJpeg.set(jpeg)
        }
    }

    fun setTxAttenuation(attenDb: Double) {
        currentAttenDb = attenDb
        pendingAttenDb = attenDb
    }

    fun stop() {
        running.set(false)
        val t = worker
        worker = null
        t?.interrupt()
        try {
            t?.join(2000)
        } catch (_: InterruptedException) {
        }
    }

    private fun runLoop() {
        var client: PlutoIioClient? = null
        var transportName = ""
        var boardSummary = ""
        try {
            val conn = openConnection()
            transportName = conn.transportName
            client = PlutoIioClient(conn)
            clientRef = client

            onStats(TxStats(running = true, transport = transportName, boardSummary = "Connecting iiod..."))
            val info = client.initialize()
            boardSummary = "${info.hwModel} (${info.fwVersion})"
            onStats(TxStats(running = true, transport = transportName, boardSummary = "Configuring AD9361..."))

            client.configureTx(
                freqHz = freqHz,
                sampleRateHz = SAMPLE_RATE_HZ,
                rfBandwidthHz = RF_BANDWIDTH_HZ,
                txAttenuationDb = currentAttenDb,
            )
            client.openTxBuffer(
                samplesCount = PlutoIioClient.DEFAULT_BUFFER_SAMPLES,
                maskHex = PlutoIioClient.TX1_IQ_MASK,
            )

            val session = Random.nextInt()
            val idlePkt = WireProtocol.idlePacket(session)
            val modulator = QpskRrcModulator()
            val wireChunk = ByteArray(WIRE_CHUNK_BYTES)
            val iqBuffer = ByteArray(WIRE_CHUNK_BYTES * QpskRrcModulator.BYTES_OUT_PER_WIRE_BYTE)

            var activePkts: List<ByteArray>? = null
            var pktIdx = 0
            var byteInPkt = 0
            var activeSource: ByteArray = idlePkt

            var seq = 1
            var framesSent = 0L
            var lastJpegBytes = 0
            var videoPackets = 0L
            var idlePackets = 0L
            var fpsWindowStartNs = System.nanoTime()
            var framesInWindow = 0L
            var txFps = 0.0
            var lastReportNs = fpsWindowStartNs

            // Prime the AD9361 DMA with a few idle packets so RX locks before the first video frame.
            var warmupChunks = 4

            while (running.get() && !Thread.currentThread().isInterrupted) {
                val attenUpdate = pendingAttenDb
                if (attenUpdate != null) {
                    pendingAttenDb = null
                    runCatching { client.setTxAttenuation(attenUpdate) }
                }

                var filled = 0
                while (filled < WIRE_CHUNK_BYTES) {
                    if (byteInPkt >= activeSource.size) {
                        val list = activePkts
                        if (list != null && pktIdx + 1 < list.size) {
                            pktIdx += 1
                            activeSource = list[pktIdx]
                            byteInPkt = 0
                            videoPackets += 1
                        } else {
                            activePkts = null
                            val nextJpeg = if (warmupChunks > 0) null else latestJpeg.getAndSet(null)
                            if (nextJpeg != null) {
                                val split = WireProtocol.splitUnit(nextJpeg, session, seq++)
                                activePkts = split
                                pktIdx = 0
                                activeSource = split[0]
                                byteInPkt = 0
                                framesSent += 1
                                framesInWindow += 1
                                lastJpegBytes = nextJpeg.size
                                videoPackets += 1
                            } else {
                                activeSource = idlePkt
                                byteInPkt = 0
                                idlePackets += 1
                            }
                        }
                    }

                    val copyLen = minOf(WIRE_CHUNK_BYTES - filled, activeSource.size - byteInPkt)
                    System.arraycopy(activeSource, byteInPkt, wireChunk, filled, copyLen)
                    filled += copyLen
                    byteInPkt += copyLen
                }

                if (warmupChunks > 0) warmupChunks -= 1

                modulator.modulate(wireChunk, 0, WIRE_CHUNK_BYTES, iqBuffer, 0)
                client.writeTxBuffer(iqBuffer, iqBuffer.size)

                val nowNs = System.nanoTime()
                val fpsElapsedSec = (nowNs - fpsWindowStartNs) / 1e9
                if (fpsElapsedSec >= 1.0) {
                    txFps = framesInWindow / fpsElapsedSec
                    framesInWindow = 0L
                    fpsWindowStartNs = nowNs
                }
                if (nowNs - lastReportNs >= 150_000_000L) {
                    lastReportNs = nowNs
                    val totalPkts = maxOf(1L, videoPackets + idlePackets)
                    val duty = 100.0 * videoPackets.toDouble() / totalPkts.toDouble()
                    onStats(
                        TxStats(
                            running = true,
                            transport = transportName,
                            boardSummary = boardSummary,
                            framesSent = framesSent,
                            txFps = txFps,
                            lastJpegBytes = lastJpegBytes,
                            videoPackets = videoPackets,
                            idlePackets = idlePackets,
                            videoDutyPct = duty,
                            sampleRateMsps = SAMPLE_RATE_HZ / 1e6,
                        )
                    )
                }
            }
        } catch (exc: Exception) {
            if (running.get()) {
                onStats(
                    TxStats(
                        running = false,
                        transport = transportName,
                        boardSummary = boardSummary,
                        error = exc.message ?: exc.javaClass.simpleName,
                    )
                )
            }
        } finally {
            running.set(false)
            clientRef = null
            try {
                client?.closeTxBuffer()
            } catch (_: Exception) {
            }
            try {
                client?.close()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        const val SAMPLE_RATE_HZ = 2_048_000L
        const val RF_BANDWIDTH_HZ = 614_400L
        const val WIRE_CHUNK_BYTES = 2048 // 2048 * 64 = 131,072 bytes = 32,768 complex int16 samples
    }
}
