package dev.naominet.lazer

import android.view.Display
import android.view.Window

/** Applies a temporary refresh preference to the window hosting the canvas. */
internal class PluginCanvasRefresh {
    private data class Preference(val modeId: Int, val rate: Float)

    private var previous: Preference? = null
    private var applied: Preference? = null

    fun update(window: Window, fps: Float) {
        val target = if (fps.isFinite() && fps > 60f) {
            window.decorView.display?.let { selectRate(it, fps) }
        } else {
            null
        }
        if (target == null && previous == null) return

        val attributes = window.attributes
        val current = Preference(attributes.preferredDisplayModeId, attributes.preferredRefreshRate)
        if (current != applied) {
            // Another window policy may have replaced our hint while playing.
            previous = null
            applied = null
        }
        // An explicit mode ID takes precedence over preferredRefreshRate.
        val desired = target?.let { Preference(0, it) } ?: previous ?: return
        if (target == null) {
            previous = null
            applied = null
        } else if (current != desired) {
            if (previous == null) previous = current
            applied = desired
        }
        if (desired == current) return
        attributes.preferredDisplayModeId = desired.modeId
        attributes.preferredRefreshRate = desired.rate
        window.attributes = attributes
    }

    private fun selectRate(display: Display, fps: Float): Float? {
        val current = display.mode
        val rates = display.supportedModes
            .filter {
                it.physicalWidth == current.physicalWidth &&
                    it.physicalHeight == current.physicalHeight &&
                    it.refreshRate.isFinite() && it.refreshRate > 60.5f
            }
            .map { it.refreshRate }
        // Treat fractional display rates such as 119.88 Hz as 120 Hz.
        return rates.filter { it + 0.5f >= fps }.minOrNull() ?: rates.maxOrNull()
    }
}
