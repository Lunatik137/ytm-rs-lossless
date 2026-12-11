package com.ytmrs.lossless.update

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow

sealed interface InstallCallbackEvent {
    data class PendingUserAction(val confirmIntent: Intent) : InstallCallbackEvent
    data object Success : InstallCallbackEvent
    data class Aborted(val message: String) : InstallCallbackEvent
    data class Failed(val status: Int, val message: String) : InstallCallbackEvent
}

object UpdateInstallBus {
    private val _events = MutableSharedFlow<InstallCallbackEvent>(extraBufferCapacity = 16)
    val events: SharedFlow<InstallCallbackEvent> = _events.asSharedFlow()

    fun emit(event: InstallCallbackEvent) {
        _events.tryEmit(event)
    }
}

class UpdateInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val statusMsg = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE).orEmpty()
        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val confirmIntent = extractExtraIntent(intent)
                if (confirmIntent != null) {
                    UpdateInstallBus.emit(InstallCallbackEvent.PendingUserAction(confirmIntent))
                } else {
                    UpdateInstallBus.emit(
                        InstallCallbackEvent.Failed(
                            status,
                            "Hệ thống yêu cầu xác nhận nhưng không cung cấp Intent cài đặt."
                        )
                    )
                }
            }
            PackageInstaller.STATUS_SUCCESS -> UpdateInstallBus.emit(InstallCallbackEvent.Success)
            PackageInstaller.STATUS_FAILURE_ABORTED -> {
                UpdateInstallBus.emit(InstallCallbackEvent.Aborted("Bạn đã hủy cài đặt bản cập nhật."))
            }
            else -> {
                val friendly = when (status) {
                    PackageInstaller.STATUS_FAILURE_BLOCKED -> "Cài đặt bị hệ thống chặn"
                    PackageInstaller.STATUS_FAILURE_CONFLICT -> "Xung đột chữ ký hoặc gói đã cài"
                    PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> "Gói APK không tương thích với thiết bị"
                    PackageInstaller.STATUS_FAILURE_INVALID -> "Tệp APK không hợp lệ hoặc bị hỏng"
                    PackageInstaller.STATUS_FAILURE_STORAGE -> "Không đủ dung lượng lưu trữ để cài đặt"
                    else -> "Cài đặt thất bại (mã $status)"
                }
                val detail = if (statusMsg.isNotBlank()) "$friendly: $statusMsg" else friendly
                UpdateInstallBus.emit(InstallCallbackEvent.Failed(status, detail))
            }
        }
    }

    private fun extractExtraIntent(intent: Intent): Intent? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_INTENT)
        }
}
