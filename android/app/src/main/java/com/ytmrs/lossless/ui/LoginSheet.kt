package com.ytmrs.lossless.ui

import android.annotation.SuppressLint
import android.content.Context
import android.view.MotionEvent
import android.view.ViewGroup
import android.view.inputmethod.InputMethodManager
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.ytmrs.lossless.data.PlatformMode
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

private const val MOBILE_CHROME_UA =
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Mobile Safari/537.36"

private class WebViewFocusBridge(private val webView: WebView) {
    @JavascriptInterface
    fun ensureInputFocus() {
        webView.post {
            if (!webView.hasFocus()) {
                webView.requestFocus()
                webView.requestFocusFromTouch()
            }
            val imm = webView.context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showSoftInput(webView, InputMethodManager.SHOW_IMPLICIT)
        }
    }
}

private const val FOCUS_FIX_JS = """
(function() {
  if (window.__ytmFocusHooked) {
    var ae = document.activeElement;
    if (ae && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA') && window.AndroidFocusBridge) {
      window.AndroidFocusBridge.ensureInputFocus();
    }
    return;
  }
  window.__ytmFocusHooked = true;
  function ping() {
    var ae = document.activeElement;
    if (ae && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA') && window.AndroidFocusBridge) {
      window.AndroidFocusBridge.ensureInputFocus();
    }
  }
  document.addEventListener('focusin', function(e) {
    var t = e.target;
    if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') && window.AndroidFocusBridge) {
      window.AndroidFocusBridge.ensureInputFocus();
    }
  }, true);
  document.addEventListener('touchend', function(e) {
    var t = e.target;
    if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      setTimeout(ping, 60);
    }
  }, true);
  setInterval(ping, 450);
})();
"""

@SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility", "JavascriptInterface")
@Composable
fun LoginSheet(
    platform: PlatformMode,
    onGoogleCookie: (String) -> Unit,
    onSpotifySpDc: (String) -> Unit,
    onDismiss: () -> Unit
) {
    val isSp = platform == PlatformMode.SPOTIFY
    val accent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    val startUrl = if (isSp) {
        "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F"
    } else {
        "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F"
    }

    var completed by remember { mutableStateOf(false) }
    var loadProgress by remember { mutableIntStateOf(15) }
    var showManualBar by remember { mutableStateOf(false) }
    var manualInput by remember { mutableStateOf("") }

    fun checkCookies() {
        if (completed) return
        val cm = CookieManager.getInstance()
        if (isSp) {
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
                completed = true
                cm.flush()
                onSpotifySpDc(spDc)
            }
        } else {
            val ytmCookie = cm.getCookie("https://music.youtube.com").orEmpty()
            if (ytmCookie.contains("SAPISID=") || ytmCookie.contains("__Secure-3PAPISID=")) {
                completed = true
                cm.flush()
                onGoogleCookie(ytmCookie)
            }
        }
    }

    LaunchedEffect(platform) {
        while (isActive && !completed) {
            delay(1000)
            checkCookies()
        }
    }

    // 100% opaque container that blocks underlying touches WITHOUT using .clickable{} (which steals focus from WebView inputs)
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color(0xFF0A0B0E))
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) {
                        awaitPointerEvent()
                    }
                }
            }
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding()
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(Color(0xFF13151B))
                .padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onDismiss) {
                Icon(Icons.Rounded.Close, contentDescription = "Đóng", tint = Color.White)
            }
            Spacer(Modifier.width(4.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = if (isSp) "Đăng nhập Spotify" else "Đăng nhập YouTube Music",
                    color = Color.White,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.Bold
                )
                Text(
                    text = "Cookie chỉ lưu cục bộ trên máy bạn",
                    color = AppColors.TextSecondary,
                    fontSize = 11.5.sp
                )
            }
            IconButton(onClick = { showManualBar = !showManualBar }) {
                Icon(Icons.Rounded.Key, contentDescription = "Nhập cookie", tint = AppColors.TextSecondary)
            }
            TextButton(onClick = { checkCookies() }) {
                Text("Xong", color = accent, fontWeight = FontWeight.Bold)
            }
        }

        if (loadProgress in 1..99) {
            LinearProgressIndicator(
                progress = { loadProgress / 100f },
                color = accent,
                trackColor = Color(0xFF1B1E26),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(2.5.dp)
            )
        }

        if (showManualBar) {
            Surface(
                color = Color(0xFF151820),
                modifier = Modifier.fillMaxWidth()
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    OutlinedTextField(
                        value = manualInput,
                        onValueChange = { manualInput = it },
                        placeholder = {
                            Text(
                                text = if (isSp) "Dán giá trị sp_dc..." else "Dán chuỗi cookie Google...",
                                fontSize = 12.sp
                            )
                        },
                        singleLine = true,
                        modifier = Modifier.weight(1f)
                    )
                    Button(
                        onClick = {
                            val raw = manualInput.trim()
                            if (raw.isNotEmpty()) {
                                if (isSp) {
                                    val spDc = raw.removePrefix("sp_dc=").substringBefore(";").trim()
                                    if (spDc.isNotEmpty()) onSpotifySpDc(spDc)
                                } else {
                                    onGoogleCookie(raw)
                                }
                            }
                        },
                        shape = RoundedCornerShape(10.dp),
                        colors = ButtonDefaults.buttonColors(containerColor = accent)
                    ) {
                        Text("Lưu", color = if (isSp) Color.Black else Color.White, fontWeight = FontWeight.Bold)
                    }
                }
            }
        }

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .background(Color.White)
        ) {
            AndroidView(
                factory = { ctx ->
                    WebView(ctx).apply {
                        layoutParams = ViewGroup.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT
                        )
                        isFocusable = true
                        isFocusableInTouchMode = true
                        requestFocus()

                        setOnTouchListener { v, ev ->
                            if (ev.action == MotionEvent.ACTION_DOWN) {
                                if (!v.hasFocus()) {
                                    v.requestFocus()
                                    v.requestFocusFromTouch()
                                }
                            }
                            false
                        }

                        addJavascriptInterface(WebViewFocusBridge(this), "AndroidFocusBridge")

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
                                loadProgress = newProgress
                            }
                        }
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(
                                view: WebView?,
                                request: WebResourceRequest?
                            ): Boolean {
                                checkCookies()
                                return false
                            }

                            override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
                                super.doUpdateVisitedHistory(view, url, isReload)
                                // Google's Next -> Password screen is an SPA route change: re-focus WebView + hook password input!
                                view?.postDelayed({
                                    view.requestFocus()
                                    view.requestFocusFromTouch()
                                    view.evaluateJavascript(FOCUS_FIX_JS, null)
                                }, 180L)
                            }

                            override fun onPageFinished(view: WebView?, url: String?) {
                                super.onPageFinished(view, url)
                                view?.evaluateJavascript(FOCUS_FIX_JS, null)
                                checkCookies()
                            }
                        }
                        loadUrl(startUrl)
                    }
                },
                modifier = Modifier.fillMaxSize()
            )
        }
    }
}
