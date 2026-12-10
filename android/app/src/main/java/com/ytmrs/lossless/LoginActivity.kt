package com.ytmrs.lossless

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.InputMethodManager
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.enableEdgeToEdge
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.ytmrs.lossless.data.PlatformMode

class LoginActivity : ComponentActivity() {

    companion object {
        const val EXTRA_PLATFORM = "extra_platform"
        const val EXTRA_TOKEN = "extra_token"
        private const val MOBILE_CHROME_UA =
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Mobile Safari/537.36"

        fun createIntent(context: Context, platform: PlatformMode): Intent =
            Intent(context, LoginActivity::class.java).putExtra(EXTRA_PLATFORM, platform.name)
    }

    private lateinit var platform: PlatformMode
    private lateinit var webView: WebView
    private lateinit var progressBar: ProgressBar
    private lateinit var manualBar: LinearLayout
    private lateinit var manualInput: EditText

    private val handler = Handler(Looper.getMainLooper())
    private var completed = false
    private var lastVisitedUrl: String? = null

    private val cookiePoll = object : Runnable {
        override fun run() {
            if (!completed) {
                checkCookies()
                handler.postDelayed(this, 1000L)
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        platform = intent.getStringExtra(EXTRA_PLATFORM)
            ?.let { runCatching { PlatformMode.valueOf(it) }.getOrNull() }
            ?: PlatformMode.YOUTUBE
        val isSp = platform == PlatformMode.SPOTIFY
        val accentColor = if (isSp) Color.parseColor("#1DB954") else Color.parseColor("#FF0033")
        val startUrl = if (isSp) {
            "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F"
        } else {
            "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F"
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0A0B0E"))
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }

        // Top toolbar (pure Android Views — zero Compose IME focus interference)
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#13151B"))
            setPadding(dp(8), dp(8), dp(10), dp(8))
        }

        val closeBtn = Button(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            background = null
            minWidth = dp(40)
            minimumWidth = dp(40)
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(4)
                marginEnd = dp(8)
            }
        }
        val titleTv = TextView(this).apply {
            text = if (isSp) "Đăng nhập Spotify" else "Đăng nhập YouTube Music"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        val subTv = TextView(this).apply {
            text = "Cookie chỉ lưu cục bộ trên máy bạn"
            setTextColor(Color.parseColor("#A5AAB8"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleCol.addView(titleTv)
        titleCol.addView(subTv)

        val keyBtn = Button(this).apply {
            text = "Cookie"
            isAllCaps = false
            setTextColor(Color.parseColor("#A5AAB8"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            background = null
            minWidth = dp(48)
            minimumWidth = dp(48)
            setOnClickListener {
                manualBar.visibility = if (manualBar.visibility == View.VISIBLE) View.GONE else View.VISIBLE
            }
        }

        val doneBtn = Button(this).apply {
            text = "Xong"
            isAllCaps = false
            setTextColor(accentColor)
            setTypeface(null, Typeface.BOLD)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            background = null
            minWidth = dp(48)
            minimumWidth = dp(48)
            setOnClickListener { checkCookies() }
        }

        topBar.addView(closeBtn)
        topBar.addView(titleCol)
        topBar.addView(keyBtn)
        topBar.addView(doneBtn)
        root.addView(topBar)

        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            progress = 15
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(3))
            progressDrawable.setTint(accentColor)
        }
        root.addView(progressBar)

        // Optional manual cookie input row
        manualBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#151820"))
            setPadding(dp(12), dp(8), dp(12), dp(8))
            visibility = View.GONE
        }
        manualInput = EditText(this).apply {
            hint = if (isSp) "Dán giá trị sp_dc..." else "Dán chuỗi cookie Google..."
            setHintTextColor(Color.parseColor("#8890A0"))
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            isSingleLine = true
            setBackgroundColor(Color.parseColor("#1E222D"))
            setPadding(dp(10), dp(8), dp(10), dp(8))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        }
        val saveManualBtn = Button(this).apply {
            text = "Lưu"
            isAllCaps = false
            setTextColor(if (isSp) Color.BLACK else Color.WHITE)
            setTypeface(null, Typeface.BOLD)
            background = GradientDrawable().apply {
                setColor(accentColor)
                cornerRadius = dp(10).toFloat()
            }
            setOnClickListener {
                val raw = manualInput.text.toString().trim()
                if (raw.isNotEmpty()) {
                    val token = if (isSp) {
                        raw.removePrefix("sp_dc=").substringBefore(";").trim()
                    } else {
                        raw
                    }
                    if (token.isNotEmpty()) deliverToken(token)
                }
            }
        }
        manualBar.addView(manualInput)
        manualBar.addView(saveManualBtn)
        root.addView(manualBar)

        webView = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                0,
                1f
            )
            isFocusable = true
            isFocusableInTouchMode = true

            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)
            cm.setAcceptThirdPartyCookies(this, true)

            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.databaseEnabled = true
            settings.useWideViewPort = true
            settings.loadWithOverviewMode = true
            settings.loadsImagesAutomatically = true
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            settings.setSupportMultipleWindows(false)
            settings.userAgentString = MOBILE_CHROME_UA

            webChromeClient = object : WebChromeClient() {
                override fun onProgressChanged(view: WebView?, newProgress: Int) {
                    progressBar.progress = newProgress
                    progressBar.visibility = if (newProgress in 1..99) View.VISIBLE else View.GONE
                }
            }

            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                    checkCookies()
                    return false
                }

                override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
                    super.doUpdateVisitedHistory(view, url, isReload)
                    if (url != null && url != lastVisitedUrl) {
                        lastVisitedUrl = url
                        // One-shot native focus/IME rebind when Google moves from email -> password challenge
                        view?.postDelayed({
                            if (!isFinishing && !isDestroyed) {
                                view.requestFocus()
                                val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                                imm?.restartInput(view)
                            }
                        }, 250L)
                    }
                }

                override fun onPageFinished(view: WebView?, url: String?) {
                    super.onPageFinished(view, url)
                    checkCookies()
                }
            }
            loadUrl(startUrl)
        }
        root.addView(webView)
        setContentView(root)

        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val sysBars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            v.setPadding(sysBars.left, sysBars.top, sysBars.right, sysBars.bottom)
            insets
        }

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (webView.canGoBack()) {
                    webView.goBack()
                } else {
                    setResult(RESULT_CANCELED)
                    finish()
                }
            }
        })

        handler.postDelayed(cookiePoll, 1000L)
    }

    private fun checkCookies() {
        if (completed) return
        val cm = CookieManager.getInstance()
        if (platform == PlatformMode.SPOTIFY) {
            val openCookie = cm.getCookie("https://open.spotify.com").orEmpty()
            val acctCookie = cm.getCookie("https://accounts.spotify.com").orEmpty()
            val rootCookie = cm.getCookie("https://.spotify.com").orEmpty()
            val combined = "$openCookie; $acctCookie; $rootCookie"
            val spDc = combined.split(";")
                .map { it.trim() }
                .firstOrNull { it.startsWith("sp_dc=") }
                ?.substringAfter("sp_dc=")
                ?.trim()
            if (!spDc.isNullOrBlank() && spDc.length > 10) {
                cm.flush()
                deliverToken(spDc)
            }
        } else {
            val ytmCookie = cm.getCookie("https://music.youtube.com").orEmpty()
            if (ytmCookie.contains("SAPISID=") || ytmCookie.contains("__Secure-3PAPISID=")) {
                cm.flush()
                deliverToken(ytmCookie)
            }
        }
    }

    private fun deliverToken(token: String) {
        if (completed) return
        completed = true
        setResult(
            RESULT_OK,
            Intent()
                .putExtra(EXTRA_PLATFORM, platform.name)
                .putExtra(EXTRA_TOKEN, token)
        )
        finish()
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        if (::webView.isInitialized) {
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.destroy()
        }
        super.onDestroy()
    }
}
