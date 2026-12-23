package dev.nathan.rex.voice

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import dev.nathan.rex.MainActivity

/**
 * Invisible stop between the Quick Settings tile and the voice service. It is not exported: only
 * Rex's own tile can start it, so no link or other app can open the microphone this way.
 */
class BosunTileActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        if (BosunQuickStart.talkHere(this) == BosunQuickStart.Outcome.NEEDS_MIC_PERMISSION) {
            // Rex asks for the microphone itself; the voice sheet is where that happens.
            startActivity(
                Intent(this, MainActivity::class.java)
                    .putExtra("rex_voice_sheet", "open")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        }

        finish()
    }
}
