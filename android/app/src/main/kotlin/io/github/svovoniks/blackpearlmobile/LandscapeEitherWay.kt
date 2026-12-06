package io.github.svovoniks.blackpearlmobile

import android.app.Activity
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.OrientationEventListener
import android.view.Surface
import kotlin.math.abs

/**
 * A wide video's player: landscape, turned over when the phone is turned over, even while auto-rotate is off. Android's
 * sensor landscape should do this, but some phones keep it to one side while the rotation is locked. So the app reads
 * the phone's tilt itself and asks for the one side it is held in, which every phone honors.
 *
 * The full screen of a player that turns with the phone uses it too, while auto-rotate is off (PictureInPicture.kt).
 *
 * It ends when the player asks for another shape or closes (stop()), and by itself once anything else asks for one. The
 * sensor rests while the app is out of sight; in the small window its readings are ignored.
 */
class LandscapeEitherWay(private val activity: Activity) {
    private var listener: OrientationEventListener? = null
    // What this asked of the activity last; anything else there means someone else asked since.
    private var asked = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    private var hidden = false
    private val handler = Handler(Looper.getMainLooper())
    private var pending = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    private val settle = Runnable { turnTo(pending) }

    fun start() {
        val side = currentSide()
        // Upright now (the player just opened): Android picks the side until the phone says which.
        ask(side ?: ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE)
        if (!hidden) listen()
    }

    private fun ask(requested: Int) {
        asked = requested
        activity.requestedOrientation = requested
    }

    private fun mine(): Boolean =
        asked != ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED && activity.requestedOrientation == asked

    private fun listen() {
        if (listener != null) return
        val created = object : OrientationEventListener(activity) {
            override fun onOrientationChanged(degrees: Int) = heard(degrees)
        }
        if (!created.canDetectOrientation()) return
        listener = created
        created.enable()
    }

    private fun heard(degrees: Int) {
        if (!mine()) {
            stop()
            return
        }
        if (degrees == OrientationEventListener.ORIENTATION_UNKNOWN) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && activity.isInPictureInPictureMode) return
        // Well inside a quarter, so a phone held at an angle or lying almost flat doesn't count.
        val quarter = ((degrees + 45) / 90) % 4
        if (abs(degrees - quarter * 90).let { minOf(it, 360 - it) } > 30) return
        // The phone turned clockwise by a quarter shows its picture turned the other way.
        val side = sideOf((4 - quarter) % 4) ?: return
        if (side == pending) return
        pending = side
        handler.removeCallbacks(settle)
        // Held that way for a moment, as Android itself waits, so a wobble doesn't turn the picture.
        handler.postDelayed(settle, 300)
    }

    private fun turnTo(side: Int) {
        if (!mine() || side == ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED || side == asked) return
        ask(side)
    }

    /** The landscape side for this display rotation (Surface.ROTATION_*), or null for an upright one. */
    private fun sideOf(rotation: Int): Int? {
        val naturalPortrait = naturalPortrait() ?: return null
        return when {
            naturalPortrait && rotation == Surface.ROTATION_90 -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            naturalPortrait && rotation == Surface.ROTATION_270 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
            !naturalPortrait && rotation == Surface.ROTATION_0 -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            !naturalPortrait && rotation == Surface.ROTATION_180 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
            else -> null
        }
    }

    private fun currentSide(): Int? = displayRotation()?.let { sideOf(it) }

    // Whether the device stands upright with its display unturned: a phone, not most tablets.
    private fun naturalPortrait(): Boolean? {
        val shape = activity.resources.configuration.orientation
        if (shape != Configuration.ORIENTATION_PORTRAIT && shape != Configuration.ORIENTATION_LANDSCAPE) return null
        val rotation = displayRotation() ?: return null
        val upright = rotation == Surface.ROTATION_0 || rotation == Surface.ROTATION_180
        return upright == (shape == Configuration.ORIENTATION_PORTRAIT)
    }

    private fun displayRotation(): Int? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display?.rotation
        } else {
            @Suppress("DEPRECATION")
            activity.windowManager.defaultDisplay.rotation
        }
    } catch (e: UnsupportedOperationException) {
        null
    }

    /** Out of sight: the sensor rests. */
    fun hide() {
        hidden = true
        quiet()
    }

    /** Back in sight: listening again, if the player still wants landscape either way. */
    fun show() {
        hidden = false
        if (mine()) listen()
    }

    private fun quiet() {
        handler.removeCallbacks(settle)
        pending = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        listener?.disable()
        listener = null
    }

    fun stop() {
        quiet()
        asked = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    }

    /** Whether it follows the phone now (until anything else asks for a shape). */
    val active: Boolean get() = mine()

    /** Ends it, as stop(); true if the activity still has the shape this asked for, which the caller then replaces. */
    fun end(): Boolean {
        val owned = mine()
        stop()
        return owned
    }
}
