package dev.localdrop.localdrop

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import androidx.annotation.RequiresApi

/**
 * Follows the Wi-Fi network:
 *
 * - binds the process to it, so the node's sockets use Wi-Fi even when Android prefers
 *   mobile data (a Wi-Fi without internet is not the default network, and traffic to the
 *   LAN would otherwise leave through mobile data and fail);
 * - reports its name (SSID) to [onName], which needs the location permission (Android
 *   hides the name without it) and gives `null` when it's unknown.
 *
 * [start] again after the permission is granted: callbacks registered before it keep
 * getting the name redacted.
 */
class WifiWatcher(context: Context, private val onName: (String?) -> Unit) {
    private val cm = context.getSystemService(ConnectivityManager::class.java)
    private val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var bound: Network? = null

    fun start() {
        stop()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        val cb = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Callback(ConnectivityManager.NetworkCallback.FLAG_INCLUDE_LOCATION_INFO)
        } else {
            Callback()
        }
        callback = cb
        cm.registerNetworkCallback(request, cb)
    }

    fun stop() {
        callback?.let { runCatching { cm.unregisterNetworkCallback(it) } }
        callback = null
    }

    private inner class Callback : ConnectivityManager.NetworkCallback {
        constructor() : super()

        @RequiresApi(Build.VERSION_CODES.S)
        constructor(flags: Int) : super(flags)

        override fun onAvailable(network: Network) {
            bound = network
            cm.bindProcessToNetwork(network)
        }

        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            val raw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (caps.transportInfo as? WifiInfo)?.ssid
            } else {
                @Suppress("DEPRECATION")
                wifi.connectionInfo?.ssid
            }
            onName(clean(raw))
        }

        override fun onLost(network: Network) {
            if (bound == network) {
                bound = null
                cm.bindProcessToNetwork(null)
                onName(null)
            }
        }
    }

    companion object {
        /** `"Home"` → `Home`; Android's placeholder for a hidden name → `null`. */
        fun clean(ssid: String?): String? {
            if (ssid == null || ssid == WifiManager.UNKNOWN_SSID) return null
            val s = ssid.removeSurrounding("\"")
            return s.takeIf { it.isNotBlank() && it != "<unknown ssid>" }
        }
    }
}
