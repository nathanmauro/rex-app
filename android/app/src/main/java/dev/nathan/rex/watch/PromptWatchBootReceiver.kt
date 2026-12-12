package dev.nathan.rex.watch

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * A reboot or an app update kills the watch. Both are allowed to start a foreground service from
 * the background, so the watch comes back without Rex being opened.
 */
class PromptWatchBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED -> PromptWatchService.sync(context)
        }
    }
}
