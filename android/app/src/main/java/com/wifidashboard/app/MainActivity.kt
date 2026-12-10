package com.wifidashboard.app

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.ConnectivityManager
import android.os.Build
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.webkit.CookieManager
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.window.OnBackInvokedDispatcher
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.URL
import java.util.concurrent.Callable
import java.util.concurrent.ExecutorCompletionService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The Wi-Fi Dashboard that runs on the laptop, full screen on the phone.
 *
 * It finds the laptop by itself: first at the address that worked last time, then by asking
 * every address on the phone's Wi-Fi for the dashboard (so a new address from the router is
 * no problem). The dashboard's own pairing screen sets a login cookie; the app keeps a copy of
 * it and hands it to the laptop at whatever address it has now, so the phone pairs only once.
 */
class MainActivity : Activity() {

    private lateinit var web: WebView
    private lateinit var panel: LinearLayout
    private lateinit var spinner: ProgressBar
    private lateinit var message: TextView
    private lateinit var retry: Button
    private var host: String? = null
    private var pageFailed = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val bg = Color.parseColor("#04070F")
        val root = FrameLayout(this).apply { setBackgroundColor(bg) }

        web = WebView(this).apply {
            setBackgroundColor(bg)
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            webViewClient = DashboardClient()
            visibility = View.INVISIBLE
        }
        root.addView(web, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))

        panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            val pad = dp(32)
            setPadding(pad, pad, pad, pad)
        }
        spinner = ProgressBar(this)
        message = TextView(this).apply {
            setTextColor(Color.parseColor("#BCCADF"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            gravity = Gravity.CENTER
            setPadding(0, dp(20), 0, dp(20))
        }
        retry = Button(this).apply {
            text = "Try again"
            setOnClickListener { connect() }
        }
        panel.addView(spinner)
        panel.addView(message)
        panel.addView(retry)
        root.addView(panel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))

        // Keep the dashboard clear of the status bar and the navigation bar.
        root.setOnApplyWindowInsetsListener { v, insets ->
            if (Build.VERSION.SDK_INT >= 30) {
                val b = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                v.setPadding(b.left, b.top, b.right, b.bottom)
            } else {
                @Suppress("DEPRECATION")
                v.setPadding(insets.systemWindowInsetLeft, insets.systemWindowInsetTop, insets.systemWindowInsetRight, insets.systemWindowInsetBottom)
            }
            insets
        }
        setContentView(root)

        if (Build.VERSION.SDK_INT >= 33) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT) { goBack() }
        }
        connect()
    }

    @Deprecated("Used on Android 12 and older")
    override fun onBackPressed() = goBack()

    override fun onPause() {
        super.onPause()
        CookieManager.getInstance().flush()   // keep the phone's pairing
    }

    private fun goBack() { if (web.canGoBack()) web.goBack() else finish() }

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

    private fun showStatus(text: String, busy: Boolean) {
        web.visibility = View.INVISIBLE
        panel.visibility = View.VISIBLE
        spinner.visibility = if (busy) View.VISIBLE else View.GONE
        retry.visibility = if (busy) View.GONE else View.VISIBLE
        message.text = text
    }

    /** Find the laptop (last address first, then the whole Wi-Fi) and open the dashboard. */
    private fun connect() {
        showStatus("Looking for the laptop on your Wi-Fi…", true)
        val prefs = getPreferences(MODE_PRIVATE)
        val last = prefs.getString("host", DEFAULT_HOST)
        // Paired before the app kept its own copy: take the login from the address it was made at.
        if (prefs.getString("token", null) == null) {
            listOfNotNull(last, DEFAULT_HOST).firstNotNullOfOrNull { tokenAt(it) }
                ?.let { prefs.edit().putString("token", it).apply() }
        }
        Thread {
            val found = last?.takeIf { probe(it) } ?: searchWifi()
            runOnUiThread {
                if (found == null) {
                    showStatus("Can't find the laptop.\n\nMake sure it's switched on and awake, and that this phone is on your home Wi-Fi.", false)
                } else {
                    host = found
                    prefs.edit().putString("host", found).apply()
                    val url = "http://$found:$PORT/"
                    val token = prefs.getString("token", null)
                    if (token == null) {
                        web.loadUrl(url)
                    } else {
                        // The laptop's address may be new: give the login to this address too.
                        // Set on every start, so it never runs out (WebView keeps a cookie 400 days at most).
                        val cookie = "$COOKIE=$token; Path=/; Max-Age=$MAX_AGE; HttpOnly; SameSite=Strict"
                        CookieManager.getInstance().setCookie(url, cookie) { web.loadUrl(url) }
                    }
                }
            }
        }.start()
    }

    /** The login cookie the dashboard gave this phone at an address, if any. */
    private fun tokenAt(address: String): String? =
        CookieManager.getInstance().getCookie("http://$address:$PORT")
            ?.split(';')?.map { it.trim() }
            ?.firstOrNull { it.startsWith("$COOKIE=") }
            ?.substringAfter('=')?.takeIf { it.isNotEmpty() }

    /** Keep a copy of the login (new after pairing), so a new laptop address doesn't need a new code. */
    private fun keepToken() {
        val h = host ?: return
        val token = tokenAt(h) ?: return
        val prefs = getPreferences(MODE_PRIVATE)
        if (prefs.getString("token", null) != token) prefs.edit().putString("token", token).apply()
    }

    /** Is the Wi-Fi Dashboard answering at this address? (Its /api/whoami answers even before pairing.) */
    private fun probe(address: String): Boolean = try {
        val c = URL("http://$address:$PORT/api/whoami").openConnection() as HttpURLConnection
        c.connectTimeout = 700
        c.readTimeout = 1500
        try {
            c.responseCode == 200 && c.inputStream.bufferedReader().use { it.readText() }.contains("\"lan\"")
        } finally {
            c.disconnect()
        }
    } catch (e: Exception) {
        false
    }

    /** Ask every address on the phone's Wi-Fi (a home network: x.x.x.1 to x.x.x.254) at once. */
    private fun searchWifi(): String? {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return null
        val link = cm.getLinkProperties(cm.activeNetwork) ?: return null
        val mine = link.linkAddresses.map { it.address }.firstOrNull { it is Inet4Address } ?: return null
        val b = mine.address
        val prefix = "${b[0].toInt() and 255}.${b[1].toInt() and 255}.${b[2].toInt() and 255}."
        val self = b[3].toInt() and 255
        val pool = Executors.newFixedThreadPool(48)
        try {
            val results = ExecutorCompletionService<String?>(pool)
            val count = (1..254).filter { it != self }.onEach { i -> results.submit(Callable { (prefix + i).takeIf { probe(it) } }) }.size
            repeat(count) {
                val next = results.poll(5, TimeUnit.SECONDS) ?: return null
                next.get()?.let { return it }
            }
        } finally {
            pool.shutdownNow()
        }
        return null
    }

    private inner class DashboardClient : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val url = request.url
            if (url.host == host && url.port == PORT) return false
            startActivity(Intent(Intent.ACTION_VIEW, url))   // anything else opens outside the app
            return true
        }

        override fun onPageStarted(view: WebView, url: String, favicon: android.graphics.Bitmap?) {
            pageFailed = false
        }

        override fun onPageFinished(view: WebView, url: String) {
            if (pageFailed) return
            keepToken()
            panel.visibility = View.GONE
            web.visibility = View.VISIBLE
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (!request.isForMainFrame) return
            pageFailed = true
            showStatus("Lost the laptop.\n\nIt may be asleep or switched off, or this phone left the home Wi-Fi.", false)
        }
    }

    private companion object {
        const val PORT = 8765
        const val DEFAULT_HOST = "192.168.100.176"   // the laptop's address when the app was built
        const val COOKIE = "wd_token"                // the dashboard's login cookie (Web/Api.cs)
        const val MAX_AGE = 400L * 24 * 60 * 60      // the longest a WebView keeps a cookie
    }
}
