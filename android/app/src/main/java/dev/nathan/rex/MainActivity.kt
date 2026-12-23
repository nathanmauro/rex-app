package dev.nathan.rex

import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import dev.nathan.rex.state.RexAppViewModel
import dev.nathan.rex.ui.RexAppRoot
import dev.nathan.rex.watch.RexOnScreen

/**
 * Single-activity Compose entry point (`dev.nathan.rex/.MainActivity`).
 *
 * Accepts `rexapp://` VIEW deep links and deterministic `rex_*` Intent extras
 * (`docs/design-tokens.md`). Never starts voice or auto-claims `bosun.active` on launch, resume, or
 * deep-link delivery.
 */
class MainActivity : ComponentActivity() {
    private val viewModel: RexAppViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
        )
        viewModel.applyLaunchIntent(intent)

        setContent {
            RexAppRoot(
                viewModel = viewModel,
                onSystemBarPolarityChange = { isDark ->
                    val style =
                        if (isDark) {
                            SystemBarStyle.dark(Color.TRANSPARENT)
                        } else {
                            SystemBarStyle.light(Color.TRANSPARENT, Color.TRANSPARENT)
                        }
                    enableEdgeToEdge(statusBarStyle = style, navigationBarStyle = style)
                },
            )
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        viewModel.applyLaunchIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        RexOnScreen.set(true)
    }

    override fun onResume() {
        super.onResume()
        // Arms shorter 2.5 s wake pong check ONLY; never flushes drafts or claims voice.
        viewModel.onAppForeground()
    }

    override fun onStop() {
        super.onStop()
        // A rotation stops and restarts the activity; Rex never left the screen.
        RexOnScreen.set(isChangingConfigurations)

        // Release a taken PTY when the app leaves the screen, but not on rotation.
        if (!isChangingConfigurations) {
            viewModel.onAppBackground()
        }
    }
}
