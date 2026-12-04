package lab.ofdm.livevideo

import android.Manifest
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Matrix
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Bundle
import android.util.Size
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.SeekBar
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

/**
 * Standalone Galaxy S23 Ultra camera transmitter for PlutoSky 7020 (AD9361).
 *
 * Captures CameraX frames, encodes adaptive <= 10 kB JPEGs at 8 fps, wraps them in
 * Version-1 796-byte wire packets, modulates differential QPSK + 45-tap RRC at 2.048 MSPS,
 * and streams directly to PlutoSky over USB-C OTG (IIOUSBD) or IP/Wi-Fi (:30431).
 */
class MainActivity : AppCompatActivity() {
    private lateinit var preview: PreviewView
    private lateinit var flipCameraBtn: Button
    private lateinit var transportGroup: RadioGroup
    private lateinit var modeUsbRadio: RadioButton
    private lateinit var modeIpRadio: RadioButton
    private lateinit var hostField: EditText
    private lateinit var freqField: EditText
    private lateinit var attenLabel: TextView
    private lateinit var attenSeek: SeekBar
    private lateinit var toggleBtn: Button
    private lateinit var statusView: TextView

    private lateinit var usbManager: UsbManager
    private val cameraExecutor = Executors.newSingleThreadExecutor()
    private val transmitting = AtomicBoolean(false)

    private var txEngine: PlutoTxEngine? = null
    private var useFrontCamera = false
    private var nextFrameAtMs = 0L
    private var pendingUsbStart = false
    private var lastEncodeBytes = 0
    private var lastEncodeRes = "-"
    private var txIp = DEFAULT_TX_IP
    private var usbGadgetIp = DEFAULT_USB_GADGET_IP
    private var editingUsbHost = true

    private val cameraPermission = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) startCamera() else setStatusText("Camera permission is required")
    }

    private val usbPermissionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != ACTION_USB_PERMISSION) return
            val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
            if (granted && pendingUsbStart) {
                pendingUsbStart = false
                beginTransmission()
            } else if (!granted) {
                pendingUsbStart = false
                setStatusText("USB permission denied for PlutoSky")
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        preview = findViewById(R.id.preview)
        flipCameraBtn = findViewById(R.id.flipCamera)
        transportGroup = findViewById(R.id.transportGroup)
        modeUsbRadio = findViewById(R.id.modeUsb)
        modeIpRadio = findViewById(R.id.modeIp)
        hostField = findViewById(R.id.host)
        freqField = findViewById(R.id.freqMhz)
        attenLabel = findViewById(R.id.attenLabel)
        attenSeek = findViewById(R.id.attenSeek)
        toggleBtn = findViewById(R.id.toggle)
        statusView = findViewById(R.id.status)

        val prefs = getPreferences(MODE_PRIVATE)
        txIp = prefs.getString(PREF_HOST, DEFAULT_TX_IP)?.trim().orEmpty().ifEmpty { DEFAULT_TX_IP }
        usbGadgetIp = prefs.getString(PREF_USB_GADGET_IP, DEFAULT_USB_GADGET_IP)
            ?.trim().orEmpty().ifEmpty { DEFAULT_USB_GADGET_IP }
        freqField.setText(prefs.getString(PREF_FREQ_MHZ, DEFAULT_FREQ_MHZ))
        val savedAtten = prefs.getInt(PREF_ATTEN_DB, DEFAULT_ATTEN_DB).coerceIn(0, 40)
        attenSeek.progress = savedAtten
        updateAttenLabel(savedAtten)
        val useUsb = prefs.getBoolean(PREF_USE_USB, true)
        editingUsbHost = useUsb
        if (useUsb) {
            modeUsbRadio.isChecked = true
        } else {
            modeIpRadio.isChecked = true
        }
        syncHostFieldForMode(useUsb)

        transportGroup.setOnCheckedChangeListener { _, checkedId ->
            val currentText = hostField.text.toString().trim()
            if (editingUsbHost) {
                if (currentText.isNotEmpty()) usbGadgetIp = currentText
            } else {
                if (currentText.isNotEmpty()) txIp = currentText
            }
            editingUsbHost = (checkedId == R.id.modeUsb)
            syncHostFieldForMode(editingUsbHost)
        }

        flipCameraBtn.setOnClickListener {
            useFrontCamera = !useFrontCamera
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
                == PackageManager.PERMISSION_GRANTED
            ) {
                startCamera()
            }
        }

        attenSeek.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar, progress: Int, fromUser: Boolean) {
                updateAttenLabel(progress)
                txEngine?.setTxAttenuation(progress.toDouble())
                if (fromUser) {
                    getPreferences(MODE_PRIVATE).edit().putInt(PREF_ATTEN_DB, progress).apply()
                }
            }

            override fun onStartTrackingTouch(seekBar: SeekBar) {}
            override fun onStopTrackingTouch(seekBar: SeekBar) {}
        })

        toggleBtn.setOnClickListener {
            if (transmitting.get()) stopTransmission() else beginTransmission()
        }

        ContextCompat.registerReceiver(
            this,
            usbPermissionReceiver,
            IntentFilter(ACTION_USB_PERMISSION),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )

        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
            == PackageManager.PERMISSION_GRANTED
        ) {
            startCamera()
        } else {
            cameraPermission.launch(Manifest.permission.CAMERA)
        }
    }

    override fun onDestroy() {
        stopTransmission()
        runCatching { unregisterReceiver(usbPermissionReceiver) }
        cameraExecutor.shutdown()
        super.onDestroy()
    }

    private fun syncHostFieldForMode(useUsb: Boolean) {
        hostField.setHint(if (useUsb) R.string.usb_host_hint else R.string.host_hint)
        hostField.setText(if (useUsb) usbGadgetIp else txIp)
        hostField.isEnabled = !transmitting.get()
        hostField.alpha = if (transmitting.get()) 0.55f else 1.0f
    }

    private fun updateAttenLabel(db: Int) {
        attenLabel.text = String.format(Locale.US, "TX Atten: %2d dB", db)
    }

    private fun beginTransmission() {
        val useUsb = modeUsbRadio.isChecked
        val enteredHost = hostField.text.toString().trim()
        if (useUsb) {
            usbGadgetIp = enteredHost.ifEmpty { DEFAULT_USB_GADGET_IP }
        } else {
            txIp = enteredHost.ifEmpty { DEFAULT_TX_IP }
        }
        if (enteredHost.isEmpty()) {
            hostField.setText(if (useUsb) usbGadgetIp else txIp)
        }
        val activeTxIp = txIp
        val activeUsbGadgetIp = usbGadgetIp
        val freqMhz = freqField.text.toString().trim().toDoubleOrNull()
        if (freqMhz == null || freqMhz < 70.0 || freqMhz > 6000.0) {
            setStatusText("Invalid frequency MHz (70..6000)")
            return
        }
        val freqHz = Math.round(freqMhz * 1_000_000.0)
        val attenDb = attenSeek.progress.toDouble()

        getPreferences(MODE_PRIVATE).edit()
            .putString(PREF_HOST, activeTxIp)
            .putString(PREF_USB_GADGET_IP, activeUsbGadgetIp)
            .putString(PREF_FREQ_MHZ, freqField.text.toString().trim())
            .putInt(PREF_ATTEN_DB, attenSeek.progress)
            .putBoolean(PREF_USE_USB, useUsb)
            .apply()

        var usbDevice: UsbDevice? = null
        if (useUsb) {
            usbDevice = UsbIiodTransport.findPlutoDevice(usbManager)
            if (usbDevice != null && !usbManager.hasPermission(usbDevice)) {
                pendingUsbStart = true
                val permIntent = Intent(ACTION_USB_PERMISSION).setPackage(packageName)
                val pi = PendingIntent.getBroadcast(
                    this,
                    0,
                    permIntent,
                    PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                )
                setStatusText("Requesting USB permission for PlutoSky...")
                usbManager.requestPermission(usbDevice, pi)
                return
            }
        }

        val connector: () -> IiodConnection = {
            if (useUsb) {
                val dev = usbDevice ?: UsbIiodTransport.findPlutoDevice(usbManager)
                if (dev != null) {
                    UsbIiodTransport(usbManager, dev)
                } else {
                    try {
                        TcpIiodTransport(activeUsbGadgetIp)
                    } catch (tcpErr: Exception) {
                        throw IOException(
                            "No PlutoSky USB OTG device found and $activeUsbGadgetIp unreachable (${tcpErr.message})",
                            tcpErr,
                        )
                    }
                }
            } else {
                TcpIiodTransport(activeTxIp)
            }
        }

        transmitting.set(true)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        toggleBtn.text = getString(R.string.stop)
        modeUsbRadio.isEnabled = false
        modeIpRadio.isEnabled = false
        hostField.isEnabled = false
        hostField.alpha = 0.55f
        freqField.isEnabled = false

        val label = if (useUsb) {
            if (usbDevice != null) "USB OTG" else "USB OTG / usb0 ($activeUsbGadgetIp)"
        } else {
            "TCP ip:${TcpIiodTransport.stripIpPrefix(activeTxIp)}"
        }
        setStatusText("Opening $label @ ${String.format(Locale.US, "%.1f", freqHz / 1e6)} MHz...")

        val engine = PlutoTxEngine(
            openConnection = connector,
            freqHz = freqHz,
            initialAttenDb = attenDb,
            onStats = { stats -> renderStats(stats) },
        )
        txEngine = engine
        engine.start()
    }

    private fun stopTransmission() {
        pendingUsbStart = false
        transmitting.set(false)
        txEngine?.stop()
        txEngine = null
        runOnUiThread {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            toggleBtn.text = getString(R.string.start)
            modeUsbRadio.isEnabled = true
            modeIpRadio.isEnabled = true
            freqField.isEnabled = true
            syncHostFieldForMode(modeUsbRadio.isChecked)
        }
    }

    private fun renderStats(stats: TxStats) {
        runOnUiThread {
            if (stats.error != null) {
                setStatusText("TX ERROR (${stats.transport}): ${stats.error}")
                stopTransmission()
                return@runOnUiThread
            }
            if (!stats.running) return@runOnUiThread
            val text = String.format(
                Locale.US,
                "%s | %s\nTX %.1f fps | %d frames | JPEG %d B (%s)\nPkts V/I %d/%d (duty %.0f%%) | %.3f MSPS",
                stats.boardSummary.ifBlank { "PlutoSky" },
                stats.transport,
                stats.txFps,
                stats.framesSent,
                if (stats.lastJpegBytes > 0) stats.lastJpegBytes else lastEncodeBytes,
                lastEncodeRes,
                stats.videoPackets,
                stats.idlePackets,
                stats.videoDutyPct,
                stats.sampleRateMsps,
            )
            statusView.text = text
        }
    }

    private fun startCamera() {
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            val provider = future.get()
            val previewUse = Preview.Builder().build().also {
                it.setSurfaceProvider(preview.surfaceProvider)
            }
            val analysis = ImageAnalysis.Builder()
                .setTargetResolution(Size(640, 360))
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .build()
            analysis.setAnalyzer(cameraExecutor) { image -> onFrame(image) }
            val selector = if (useFrontCamera) {
                CameraSelector.DEFAULT_FRONT_CAMERA
            } else {
                CameraSelector.DEFAULT_BACK_CAMERA
            }
            provider.unbindAll()
            provider.bindToLifecycle(this, selector, previewUse, analysis)
        }, ContextCompat.getMainExecutor(this))
    }

    private fun onFrame(image: ImageProxy) {
        try {
            val now = System.currentTimeMillis()
            if (!transmitting.get() || now < nextFrameAtMs) return
            val jpeg = encodeImageUnderBudget(image) ?: return
            nextFrameAtMs = now + FRAME_PERIOD_MS
            txEngine?.offerJpeg(jpeg)
        } catch (_: Exception) {
        } finally {
            image.close()
        }
    }

    private fun encodeImageUnderBudget(image: ImageProxy): ByteArray? {
        val raw = image.toBitmap()
        val rot = image.imageInfo.rotationDegrees
        val upright = if (rot != 0) {
            val m = Matrix().apply { postRotate(rot.toFloat()) }
            val rotated = Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, m, true)
            if (rotated !== raw) raw.recycle()
            rotated
        } else {
            raw
        }

        val maxW = if (upright.width >= upright.height) TARGET_W else TARGET_H
        val maxH = if (upright.width >= upright.height) TARGET_H else TARGET_W
        var current = scaleToFit(upright, maxW, maxH)
        if (current !== upright) upright.recycle()

        try {
            val buf = ByteArrayOutputStream(MAX_JPEG_BYTES)
            for (scaleAttempt in 0 until 4) {
                var quality = START_JPEG_QUALITY
                while (quality >= MIN_JPEG_QUALITY) {
                    buf.reset()
                    if (!current.compress(Bitmap.CompressFormat.JPEG, quality, buf)) {
                        return null
                    }
                    if (buf.size() <= MAX_JPEG_BYTES) {
                        lastEncodeBytes = buf.size()
                        lastEncodeRes = "${current.width}x${current.height}@Q$quality"
                        return buf.toByteArray()
                    }
                    quality -= 10
                }
                val nextW = (current.width * 0.85f).roundToInt()
                val nextH = (current.height * 0.85f).roundToInt()
                if (nextW < 160 || nextH < 90) break
                val smaller = Bitmap.createScaledBitmap(current, nextW, nextH, true)
                if (smaller !== current) current.recycle()
                current = smaller
            }
            return null
        } finally {
            if (!current.isRecycled) current.recycle()
        }
    }

    private fun scaleToFit(src: Bitmap, maxW: Int, maxH: Int): Bitmap {
        if (src.width <= maxW && src.height <= maxH) return src
        val ratio = minOf(maxW.toFloat() / src.width.toFloat(), maxH.toFloat() / src.height.toFloat())
        val dstW = maxOf(1, (src.width * ratio).roundToInt())
        val dstH = maxOf(1, (src.height * ratio).roundToInt())
        return Bitmap.createScaledBitmap(src, dstW, dstH, true)
    }

    private fun setStatusText(text: String) {
        runOnUiThread { statusView.text = text }
    }

    companion object {
        private const val ACTION_USB_PERMISSION = "lab.ofdm.livevideo.USB_PERMISSION"
        // App is TX-only (host PC RX defaults to 192.168.5.200 per projects/ofdm-link/README.md).
        private const val DEFAULT_TX_IP = "192.168.5.201"
        private const val DEFAULT_USB_GADGET_IP = "192.168.2.1"
        private const val DEFAULT_FREQ_MHZ = "2450.0"
        private const val DEFAULT_ATTEN_DB = 10

        private const val TARGET_W = 640
        private const val TARGET_H = 360
        private const val START_JPEG_QUALITY = 65
        private const val MIN_JPEG_QUALITY = 20
        private const val MAX_JPEG_BYTES = 10000
        private const val FRAME_PERIOD_MS = 125L

        private const val PREF_HOST = "host"
        private const val PREF_USB_GADGET_IP = "usb_gadget_ip"
        private const val PREF_FREQ_MHZ = "freq_mhz"
        private const val PREF_ATTEN_DB = "atten_db"
        private const val PREF_USE_USB = "use_usb"
    }
}
