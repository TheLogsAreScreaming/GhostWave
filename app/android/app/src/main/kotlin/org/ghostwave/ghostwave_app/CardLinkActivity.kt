package org.ghostwave.ghostwave_app

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Receives card links tapped in other apps and hands them to the one
 * [MainActivity] in GhostWave's own task, so a link never starts a second
 * copy of the UI inside the other app. Shows nothing itself.
 */
class CardLinkActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val data = intent?.data
        if (data != null && HomeSurfaces.cardOf(intent) != null) {
            startActivity(
                Intent(Intent.ACTION_VIEW, data, this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        }
        finish()
    }
}
