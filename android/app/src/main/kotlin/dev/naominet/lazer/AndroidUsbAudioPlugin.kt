package dev.naominet.lazer

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import kotlin.math.pow

/** USB discovery, permission, FD ownership and media volume. PCM stays in native code. */
class AndroidUsbAudioPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var context: Context
    private lateinit var manager: UsbManager
    private lateinit var audio: AudioManager
    private lateinit var channel: MethodChannel
    private val main = Handler(Looper.getMainLooper())
    private val sessions = UsbAudioSessionState<MethodChannel.Result, UsbDeviceConnection>(
        fileDescriptor = { it.fileDescriptor },
        disposeConnection = { it.close() },
    )
    private lateinit var permissionAction: String
    private var requestCode = 0

    // Some Android builds only deliver the attach intent to a chosen USB handler.
    // Re-enumerate when the system finishes registering a USB audio route too.
    private val audioDevices = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) {
            if (added.any { it.isSink && (it.type == AudioDeviceInfo.TYPE_USB_DEVICE ||
                    it.type == AudioDeviceInfo.TYPE_USB_HEADSET) }) {
                channel.invokeMethod("devicesChanged", null)
            }
        }
    }

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == permissionAction) {
                // The immutable PendingIntent retains our identity even on builds
                // that drop the framework's fill-in extras. Check the live grant.
                val name = intent.getStringExtra(PERMISSION_DEVICE) ?: return
                val id = "android-usb:$name"
                val results = sessions.completePermission(id, intent.getStringExtra(PERMISSION_NONCE))
                if (results.isEmpty()) return
                val device = manager.deviceList[name]
                when {
                    device == null -> results.forEach {
                        it.error("usb_disconnected", "USB DAC was disconnected", null)
                    }
                    manager.hasPermission(device) -> results.forEach { openGranted(id, device, it) }
                    else -> results.forEach {
                        it.error("usb_permission_denied", "USB DAC permission was denied", null)
                    }
                }
                return
            }
            @Suppress("DEPRECATION")
            val device = intent.getParcelableExtra<UsbDevice>(UsbManager.EXTRA_DEVICE) ?: return
            if (!isUac2(device)) return
            val id = "android-usb:${device.deviceName}"
            when (intent.action) {
                UsbManager.ACTION_USB_DEVICE_ATTACHED -> channel.invokeMethod("attached", id)
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    closeDevice(id, "usb_disconnected", "USB DAC was disconnected")
                    channel.invokeMethod("detached", id)
                }
            }
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        manager = context.getSystemService(Context.USB_SERVICE) as UsbManager
        audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        // A recreated Flutter engine must not reuse the old engine's PendingIntent identity.
        permissionAction = "${context.packageName}.USB_AUDIO_PERMISSION.${UUID.randomUUID()}"
        channel = MethodChannel(binding.binaryMessenger, "dev.naominet.lazer/usb_audio")
        channel.setMethodCallHandler(this)
        val filter = IntentFilter(permissionAction).apply {
            addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        if (Build.VERSION.SDK_INT >= 33) context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        else {
            @Suppress("DEPRECATION")
            context.registerReceiver(receiver, filter)
        }
        audio.registerAudioDeviceCallback(audioDevices, main)
    }

    private fun isUac2(device: UsbDevice): Boolean = (0 until device.interfaceCount).any {
        val iface = device.getInterface(it)
        iface.interfaceClass == 1 && iface.interfaceSubclass == 2 && iface.interfaceProtocol == 0x20
    }

    private fun mediaGain(): Double {
        val stream = AudioManager.STREAM_MUSIC
        val index = audio.getStreamVolume(stream)
        if (index <= 0 || audio.isStreamMute(stream)) return 0.0
        val maximum = audio.getStreamMaxVolume(stream)
        if (maximum <= 0) return 0.0
        if (Build.VERSION.SDK_INT >= 28) {
            val db = runCatching {
                audio.getStreamVolumeDb(stream, index, AudioDeviceInfo.TYPE_USB_HEADSET)
            }.getOrNull()
            if (db == Float.NEGATIVE_INFINITY) return 0.0
            if (db != null && db.isFinite() && (db < 0 || index == maximum)) {
                return 10.0.pow(db / 20.0).coerceAtMost(1.0)
            }
        }
        val fraction = index.toDouble().coerceAtMost(maximum.toDouble()) / maximum
        return fraction * fraction
    }

    // STREAM_MUSIC has no public per-step change callback on all supported API
    // levels. Sample only during direct playback and send only actual changes.
    private var lastGain = 0.0
    private val checkVolume = object : Runnable {
        override fun run() {
            val gain = runCatching { mediaGain() }.getOrDefault(0.0)
            if (gain != lastGain) {
                lastGain = gain
                channel.invokeMethod("mediaGain", gain)
            }
            main.postDelayed(this, 100L)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "mediaGain" -> result.success(mediaGain())
                "watchMediaVolume" -> {
                    main.removeCallbacks(checkVolume)
                    lastGain = mediaGain()
                    main.postDelayed(checkVolume, 100L)
                    result.success(lastGain)
                }
                "stopMediaVolume" -> {
                    main.removeCallbacks(checkVolume)
                    result.success(null)
                }
                "listDevices" -> result.success(manager.deviceList.values.filter { isUac2(it) }.map { device ->
                    mapOf(
                        "id" to "android-usb:${device.deviceName}",
                        "name" to (device.productName ?: "USB DAC ${device.vendorId}:${device.productId}"),
                        "vendorId" to device.vendorId,
                        "productId" to device.productId,
                        "hasPermission" to manager.hasPermission(device),
                    )
                })
                "openDevice" -> {
                    val id = call.argument<String>("id") ?: throw IllegalArgumentException("Missing USB device ID")
                    require(id.startsWith("android-usb:")) { "Invalid persistent USB device ID" }
                    val device = manager.deviceList[id.removePrefix("android-usb:")]
                        ?: throw IllegalStateException("The selected USB DAC is no longer connected")
                    require(isUac2(device)) { "The selected USB device has no UAC2 streaming interface" }
                    sessions.checkConnectionCapacity(id)
                    if (manager.hasPermission(device)) openGranted(id, device, result)
                    else {
                        val request = sessions.requestPermission(id, result)
                        if (request != null) {
                            try {
                                val intent = Intent(permissionAction).setPackage(context.packageName)
                                    .putExtra(PERMISSION_DEVICE, device.deviceName)
                                    .putExtra(PERMISSION_NONCE, request.nonce)
                                val permission = PendingIntent.getBroadcast(context, ++requestCode, intent,
                                    PendingIntent.FLAG_IMMUTABLE)
                                if (sessions.setPermissionCancellation(id, request.nonce) { permission.cancel() }) {
                                    manager.requestPermission(device, permission)
                                } else permission.cancel()
                            } catch (error: Exception) {
                                sessions.completePermission(id, request.nonce).forEach {
                                    it.error("usb_audio_failed", error.message, null)
                                }
                            }
                        }
                    }
                }
                "closeDevice" -> {
                    val id = call.argument<String>("id") ?: throw IllegalArgumentException("Missing USB device ID")
                    closeDevice(id, "usb_cancelled", "USB connection request was cancelled")
                    result.success(null)
                }
                "closeAll" -> { closeAll(); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (error: UsbAudioBusyException) {
            result.error("usb_busy", error.message, null)
        } catch (error: Exception) {
            result.error("usb_audio_failed", error.message, null)
        }
    }

    private fun openGranted(id: String, device: UsbDevice, result: MethodChannel.Result) {
        try {
            // Re-check after the asynchronous permission dialog: detach may have happened meanwhile.
            if (!manager.deviceList.containsKey(device.deviceName)) throw IllegalStateException("USB DAC was disconnected")
            val connection = sessions.openConnection(id) { manager.openDevice(device) }
            result.success("android-usb-fd:${connection.fileDescriptor}")
        } catch (error: UsbAudioBusyException) {
            result.error("usb_busy", error.message, null)
        } catch (error: Exception) {
            result.error("usb_open_failed", error.message, null)
        }
    }

    private fun closeDevice(id: String, code: String, message: String) {
        val cancelled = sessions.cancelPermission(id)
        try {
            sessions.closeConnection(id)
        } finally {
            cancelled.forEach { it.error(code, message, null) }
        }
    }

    private fun closeAll() {
        main.removeCallbacks(checkVolume)
        val cancelled = sessions.cancelAllPermissions()
        try {
            sessions.closeAllConnections()
        } finally {
            cancelled.forEach { it.error("usb_cancelled", "USB connection request was cancelled", null) }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        audio.unregisterAudioDeviceCallback(audioDevices)
        try {
            context.unregisterReceiver(receiver)
        } finally {
            closeAll()
        }
    }

    private companion object {
        const val PERMISSION_NONCE = "dev.naominet.lazer.USB_AUDIO_PERMISSION_NONCE"
        const val PERMISSION_DEVICE = "dev.naominet.lazer.USB_AUDIO_PERMISSION_DEVICE"
    }
}
