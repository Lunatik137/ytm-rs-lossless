package com.ytmrs.lossless.ui

import android.annotation.SuppressLint
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.ytmrs.lossless.data.PlatformMode
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

private const val MOBILE_CHROME_UA =
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"

@SuppressLint("SetJavaScriptEnabled")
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

    fun checkCookies() {
        if (completed) return
        val cm = CookieManager.getInstance()
        if (isSp) {
            val openCookie = cm.getCookie("https://open.spotify.com").orEmpty()
            val acctCookie = cm.getCookie("https://accounts.spotify.com").orEmpty()
            val combined = "$openCookie; $acctCookie"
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

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color(0xFF0A0B0E))
            .statusBarsPadding()
            .navigationBarsPadding()
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(Color(0xFF13151B))
                .padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onDismiss) {
                Icon(Icons.Rounded.Close, contentDescription = "Close", tint = Color.White)
            }
            Spacer(Modifier.width(4.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = if (isSp) "Sign in to Spotify" else "Sign in to YouTube Music",
                    color = Color.White,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.Bold
                )
                Text(
                    text = "Cookies stay locally on this device only",
                    color = AppColors.TextSecondary,
                    fontSize = 11.5.sp
                )
            }
            TextButton(onClick = { checkCookies() }) {
                Text("Check", color = accent, fontWeight = FontWeight.Bold)
            }
        }

        AndroidView(
            factory = { ctx ->
                WebView(ctx).apply {
                    val cm = CookieManager.getInstance()
                    cm.setAcceptCookie(true)
                    cm.setAcceptThirdPartyCookies(this, true)

                    settings.javaScriptEnabled = true
                    settings.domStorageEnabled = true
                    settings.databaseEnabled = true
                    settings.userAgentString = MOBILE_CHROME_UA
                    settings.javaScriptCanOpenWindowsAutomatically = true

                    webChromeClient = WebChromeClient()
                    webViewClient = object : WebViewClient() {
                        override fun shouldOverrideUrlLoading(
                            view: WebView?,
                            request: WebResourceRequest?
                        ): Boolean {
                            checkCookies()
                            return false
                        }

                        override fun onPageFinished(view: WebView?, url: String?) {
                            super.onPageFinished(view, url)
                            checkCookies()
                        }
                    }
                    loadUrl(startUrl)
                }
            },
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
        )
    }
}
