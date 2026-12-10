package com.kiri.webviewbridge

import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class WebViewSmokeTest {
    private val page = "https://bridge.test/index.html"

    @Test
    fun bidirectionalCallsAndSameUrlReload() = runBlocking {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val html = instrumentation.context.assets.open("page.html").use { it.readBytes() }
        withContext(Dispatchers.Main) {
            val webView = WebView(instrumentation.targetContext)
            try {
                webView.settings.javaScriptEnabled = true
                webView.webViewClient = object : WebViewClient() {
                    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse =
                        if (request.url.toString() == page) WebResourceResponse("text/html", "UTF-8", html.inputStream())
                        else WebResourceResponse("text/plain", "UTF-8", 404, "Not found", emptyMap(), null)
                }
                val first = checkDocument(webView)
                val second = checkDocument(webView)
                assertNotEquals(first, second)
            } finally {
                webView.destroy()
            }
        }
    }

    private suspend fun checkDocument(webView: WebView): String = withTimeout(15_000) {
        val bridge = WebViewBridge(webView)
        val checked = CompletableDeferred<String>()
        try {
            bridge.register("native.echo") { it }
            bridge.on("page.checked") { checked.complete(it.jsonPrimitive.content) }
            val ready = bridge.initialize()
            webView.loadUrl(page)
            ready.await()
            val params = Json.parseToJsonElement("""{"echo":["桥",null,42,true]}""")
            assertEquals(params, bridge.call("page.echo", params))
            checked.await().also { assertTrue(it.isNotEmpty()) }
        } finally {
            bridge.close()
        }
    }
}
