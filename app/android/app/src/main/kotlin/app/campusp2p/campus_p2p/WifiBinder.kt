package app.campusp2p.campus_p2p

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.net.Inet4Address
import java.net.InetAddress

/**
 * Keeps the process on Wi-Fi. Android otherwise prefers mobile data when the
 * Wi-Fi has no internet, and friends are only reachable over Wi-Fi.
 */
class WifiBinder(context: Context, private val onChange: () -> Unit) {
    private data class State(val network: Network, val address: String, val gateway: String)

    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var registered = false
    private var bound: Network? = null
    private var state: State? = null

    /** Null when there is no Wi-Fi with an IPv4 address and gateway. */
    fun info(): Map<String, String>? =
        state?.let { mapOf("address" to it.address, "gateway" to it.gateway) }

    fun register() {
        if (registered) return
        registered = true
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        // The variant with a Handler needs API 26, so each callback is posted instead.
        connectivity.requestNetwork(request, object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                main.post { bind(network) }
            }

            override fun onLinkPropertiesChanged(network: Network, link: LinkProperties) {
                main.post { if (network == bound) update(network, link) }
            }

            override fun onLost(network: Network) {
                main.post { if (network == bound) lost() }
            }
        })
    }

    private fun bind(network: Network) {
        if (!connectivity.bindProcessToNetwork(network)) {
            // It is already gone again.
            lost()
            return
        }
        bound = network
        // Newer versions always follow with onLinkPropertiesChanged.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            update(network, connectivity.getLinkProperties(network))
        }
    }

    /**
     * The process stays bound to the lost network, where new connections fail,
     * until there is Wi-Fi again. Unbinding would send them out over mobile data.
     */
    private fun lost() {
        bound = null
        setState(null)
    }

    private fun update(network: Network, link: LinkProperties?) {
        val address = link?.linkAddresses?.map { it.address }?.firstNotNullOfOrNull(::usableIpv4)
        val gateway = link?.routes?.filter { it.isDefaultRoute }
            ?.firstNotNullOfOrNull { usableIpv4(it.gateway) }
        setState(
            if (address == null || gateway == null) null else State(network, address, gateway),
        )
    }

    private fun usableIpv4(address: InetAddress?): String? =
        (address as? Inet4Address)
            ?.takeUnless { it.isAnyLocalAddress || it.isLoopbackAddress || it.isLinkLocalAddress }
            ?.hostAddress

    private fun setState(new: State?) {
        // The network is part of the state: two routers often hand out the same addresses.
        if (new == state) return
        state = new
        onChange()
    }
}
