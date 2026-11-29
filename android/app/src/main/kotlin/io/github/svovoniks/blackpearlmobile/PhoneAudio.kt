package io.github.svovoniks.blackpearlmobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * What Android tells an app that plays sound itself, for the phone's own player and for the PC's sound played on the
 * phone (lib/playback/phone_audio.dart). libmpv hears none of it on its own.
 *
 * - Audio focus: the app asks for the phone's sound before it plays, and Android says when another app takes it, for
 *   good (music or a video started there), for a while (a call, a navigation prompt, an alarm: it is given back after)
 *   or briefly enough to play on more quietly (a notification, which Android 8 and later turn down by themselves).
 * - Becoming noisy: the headphones were unplugged, or Bluetooth went, and the sound is about to come out of the
 *   speaker. Players pause.
 * - A media session for the phone's video: headset and Bluetooth buttons, a watch's or a car's controls and the
 *   Assistant reach it while it plays. The PC's video has a session of its own ([RemoteSession]).
 *
 * Everything heard goes to the app, which decides what to do.
 */
object PhoneAudio {
    /** What Back and Forward skip, as the player's buttons. */
    private const val STEP_MS = 10_000

    private var channel: MethodChannel? = null
    private var app: Context? = null
    private val main = Handler(Looper.getMainLooper())

    private var focusRequest: AudioFocusRequest? = null
    private var listening = false
    private var session: MediaSession? = null
    private var described: List<Any?>? = null

    fun register(context: Context, messenger: BinaryMessenger) {
        app = context.applicationContext
        channel = MethodChannel(messenger, "blackpearl/audio").apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "request" -> result.success(request())
                        "playing" -> { listenForNoisy(call.arguments == true); result.success(null) }
                        "video" -> { showVideo(call.arguments as? Map<*, *>); result.success(null) }
                        "release" -> { release(); result.success(null) }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("failed", e.message, null)
                }
            }
        }
    }

    private fun tell(method: String, arguments: Any? = null) {
        main.post { channel?.invokeMethod(method, arguments) }
    }

    private val audio: AudioManager? get() = app?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    // ---- Audio focus ----

    private val focusChanged = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_GAIN -> tell("focus", "gain")
            AudioManager.AUDIOFOCUS_LOSS -> {
                // Gone for good: nothing comes back by itself, and the app asks again when it plays again.
                abandon()
                tell("focus", "loss")
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> tell("focus", "loss-transient")
            // Android 8 and later turn the video down by themselves for it; on Android 7 the notification plays over it.
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {}
        }
    }

    /** Asks for the phone's sound: `granted`, `delayed` (a call is on; it comes once the call ends) or `failed`. */
    private fun request(): String {
        val manager = audio ?: return "failed"
        val answer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = focusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(
                    AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build()
                )
                .setAcceptsDelayedFocusGain(true)
                // A notification turns the video down rather than pausing it.
                .setWillPauseWhenDucked(false)
                .setOnAudioFocusChangeListener(focusChanged, main)
                .build()
                .also { focusRequest = it }
            manager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            manager.requestAudioFocus(focusChanged, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        }
        return when (answer) {
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED -> "granted"
            AudioManager.AUDIOFOCUS_REQUEST_DELAYED -> "delayed"
            else -> "failed"
        }
    }

    private fun abandon() {
        val manager = audio ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { manager.abandonAudioFocusRequest(it) }
        } else {
            @Suppress("DEPRECATION")
            manager.abandonAudioFocus(focusChanged)
        }
    }

    // ---- Headphones unplugged ----

    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) tell("noisy")
        }
    }

    // Only while something plays: a paused player has nothing to say through the speaker.
    private fun listenForNoisy(on: Boolean) {
        val context = app ?: return
        if (on == listening) return
        listening = on
        if (on) {
            // A system broadcast, which reaches a receiver that isn't exported.
            ContextCompat.registerReceiver(context, noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), ContextCompat.RECEIVER_NOT_EXPORTED)
        } else {
            try {
                context.unregisterReceiver(noisy)
            } catch (e: IllegalArgumentException) {
            }
        }
    }

    // ---- The phone's video as a media session ----

    private fun showVideo(video: Map<*, *>?) {
        val context = app ?: return
        if (video == null) {
            releaseSession()
            return
        }
        val title = video["title"] as? String ?: ""
        val detail = video["detail"] as? String ?: ""
        val playing = video["playing"] == true
        val positionMs = (video["positionMs"] as? Number)?.toLong() ?: 0L
        val durationMs = (video["durationMs"] as? Number)?.toLong() ?: 0L
        val hasNext = video["hasNext"] == true

        val current = session ?: MediaSession(context, "BlackPearl player").also {
            // Always so from Android 8; before that, a session hears buttons only when it says it wants them.
            @Suppress("DEPRECATION")
            it.setFlags(MediaSession.FLAG_HANDLES_MEDIA_BUTTONS or MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS)
            it.setCallback(callback, main)
            session = it
            described = null
        }
        val description = listOf(title, detail, durationMs)
        if (description != described) {
            described = description
            current.setMetadata(
                MediaMetadata.Builder()
                    .putString(MediaMetadata.METADATA_KEY_TITLE, title)
                    .putString(MediaMetadata.METADATA_KEY_ARTIST, detail)
                    .putLong(MediaMetadata.METADATA_KEY_DURATION, if (durationMs > 0) durationMs else -1L)
                    .build()
            )
        }
        // A headset's one button plays or pauses as this says; pressed twice, it skips to the next episode.
        var actions = PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_STOP or PlaybackState.ACTION_REWIND or PlaybackState.ACTION_FAST_FORWARD or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS
        if (hasNext) actions = actions or PlaybackState.ACTION_SKIP_TO_NEXT
        if (durationMs > 0) actions = actions or PlaybackState.ACTION_SEEK_TO
        current.setPlaybackState(
            PlaybackState.Builder()
                .setActions(actions)
                .setState(if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED, positionMs, if (playing) 1f else 0f)
                .build()
        )
        if (!current.isActive) current.isActive = true
    }

    private fun button(action: String, value: Int? = null) =
        tell("button", if (value == null) action else mapOf("action" to action, "value" to value))

    private val callback = object : MediaSession.Callback() {
        override fun onPlay() = button("play")
        override fun onPause() = button("pause")
        // Stop pauses: the player stays open, as the app left it.
        override fun onStop() = button("pause")
        override fun onSkipToNext() = button("next")
        override fun onSkipToPrevious() = button("previous")
        override fun onRewind() = button("seek-by", -STEP_MS)
        override fun onFastForward() = button("seek-by", STEP_MS)
        override fun onSeekTo(pos: Long) = button("seek-to", pos.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt())
    }

    private fun releaseSession() {
        val current = session ?: return
        session = null
        described = null
        current.isActive = false
        current.release()
    }

    /**
     * Nothing plays on the phone any more: its sound goes back to whoever wants it. The video's session goes on its own
     * ("video" with nothing), as it may belong to another player than the one done.
     */
    private fun release() {
        listenForNoisy(false)
        abandon()
    }
}
