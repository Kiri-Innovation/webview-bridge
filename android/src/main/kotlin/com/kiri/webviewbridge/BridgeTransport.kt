package com.kiri.webviewbridge

import android.os.Looper
import android.webkit.WebView
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import java.lang.ref.WeakReference
import java.net.URI
import java.util.WeakHashMap

internal interface BridgeTransport {
    fun install(
        receive: (text: String, acceptReady: (() -> Unit)?) -> Unit,
        onDrop: (reason: String) -> Unit = {},
    ): Boolean

    fun send(text: String)
    fun close()
    fun checkAccess() {}
}

internal fun normalizeTrustedOrigin(raw: String): String? {
    if (raw.isBlank()) return null
    val uri = runCatching { URI(raw) }.getOrNull() ?: return null
    if (uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null) return null
    val path = uri.rawPath.orEmpty()
    if (path.isNotEmpty() && path != "/") return null
    val scheme = uri.scheme?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
    val host = uri.host?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
    val defaultPort = when (scheme) {
        "https" -> 443
        "http" -> 80
        else -> -1
    }
    val port = uri.port
    val portSuffix = if (port < 0 || port == defaultPort) "" else ":$port"
    return "$scheme://$host$portSuffix"
}

internal class AndroidTransport(webView: WebView, trustedOrigin: String? = null) : BridgeTransport {
    private val webViewRef = WeakReference(webView)
    private val normalizedOrigin: String? = trustedOrigin?.let {
        normalizeTrustedOrigin(it) ?: throw BridgeError("INVALID_ARGUMENT", "Invalid trustedOrigin")
    }
    private var reply: JavaScriptReplyProxy? = null
    private var installed = false

    override fun install(
        receive: (String, (() -> Unit)?) -> Unit,
        onDrop: (String) -> Unit,
    ): Boolean {
        checkAccess()
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) return false
        val webView = webViewRef.get() ?: return false
        if (activeTransports.containsKey(webView)) {
            WebViewCompat.removeWebMessageListener(webView, ENTRY)
        }
        val allowedOrigins = if (normalizedOrigin != null) setOf(normalizedOrigin) else setOf("*")
        WebViewCompat.addWebMessageListener(webView, ENTRY, allowedOrigins) { _, message, _, _, proxy ->
            if (message.type != WebMessageCompat.TYPE_STRING) {
                onDrop("invalid_frame")
                return@addWebMessageListener
            }
            if (reply != null && proxy !== reply) {
                onDrop("session_mismatch")
                return@addWebMessageListener
            }
            val text = message.data
            if (text == null) {
                onDrop("invalid_frame")
                return@addWebMessageListener
            }
            // Bind the reply proxy only when the protocol core accepts `ready`.
            val acceptReady: (() -> Unit)? = if (reply == null) ({ reply = proxy }) else null
            receive(text, acceptReady)
        }
        activeTransports[webView] = this
        installed = true
        return true
    }

    override fun send(text: String) {
        val target = checkNotNull(reply) { "No receiving document" }
        target.postMessage(text)
    }

    override fun close() {
        reply = null
        if (!installed) return
        installed = false
        val webView = webViewRef.get() ?: return
        if (activeTransports[webView] === this) {
            WebViewCompat.removeWebMessageListener(webView, ENTRY)
            activeTransports.remove(webView)
        }
    }

    override fun checkAccess() {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Use WebViewBridge on the main thread" }
    }

    private companion object {
        const val ENTRY = "__webViewBridgeAndroidV1"
        val activeTransports = WeakHashMap<WebView, AndroidTransport>()
    }
}
