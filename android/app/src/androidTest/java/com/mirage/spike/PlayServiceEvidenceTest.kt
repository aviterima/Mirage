package com.mirage.spike

import android.app.Notification
import android.app.NotificationManager
import android.os.Build
import android.os.SystemClock
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiSelector
import com.mirage.spike.engine.*
import com.mirage.spike.store.PrefsScenarioStore
import com.mirage.spike.store.SavedScenario
import org.junit.Assume.assumeTrue
import org.junit.Test

/** External screenrecord captures user-visible controls, not a replacement Activity or a mock service.
 * Only run via play/capture-review.sh with an isolated emulator and a silent audio backend.
 */
class PlayServiceEvidenceTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val device by lazy { UiDevice.getInstance(InstrumentationRegistry.getInstrumentation()) }
    private val notifications get() = checkNotNull(context.getSystemService(NotificationManager::class.java))

    private fun await(label: String, timeoutMs: Long = 25_000, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        while (!condition()) {
            check(SystemClock.elapsedRealtime() < deadline) { "Timed out waiting for $label" }
            SystemClock.sleep(160)
        }
    }

    private fun tap(selector: UiSelector) {
        val item = device.findObject(selector)
        check(item.waitForExists(12_000)) { "Missing control: $selector" }
        SystemClock.sleep(1050)
        check(item.click()) { "Could not activate $selector" }
    }

    private fun tap(label: String) = tap(UiSelector().text(label))

    private fun allowAfterDisclosure(title: String) {
        check(device.findObject(UiSelector().text(title)).waitForExists(8_000)) { "Missing disclosure: $title" }
        SystemClock.sleep(2100)
        tap("Continue")
        tap(UiSelector().resourceIdMatches(".*:id/permission_allow_foreground_only_button"))
    }

    private fun active(title: String) = notifications.activeNotifications.any {
        val notification = it.notification
        (notification.flags and Notification.FLAG_FOREGROUND_SERVICE) != 0 &&
            notification.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() == title
    }

    private fun showNotification(title: String, fromHome: Boolean = false) {
        // Android can defer low-priority foreground-service notifications for about ten seconds.
        await("foreground notice: $title") { active(title) }
        if (fromHome) {
            check(device.pressHome())
            SystemClock.sleep(1700)
        }
        check(device.openNotification())
        val notice = device.findObject(UiSelector().packageName("com.android.systemui").text(title))
        if (!notice.waitForExists(3500)) {
            device.swipe(device.displayWidth / 2, device.displayHeight * 4 / 5,
                device.displayWidth / 2, device.displayHeight / 3, 30)
        }
        check(notice.waitForExists(4500)) { "Notification missing from shade: $title" }
        SystemClock.sleep(2400)
        if (fromHome) check(notice.click()) else device.executeShellCommand("cmd statusbar collapse")
        SystemClock.sleep(1200)
        check(active(title)) { "Service stopped before user action" }
    }

    private fun record(name: String, body: () -> Unit) {
        assumeTrue(InstrumentationRegistry.getArguments().getString("mirageReview") == "yes")
        check(Build.HARDWARE in setOf("ranchu", "goldfish") && Build.VERSION.SDK_INT == 34)
        check(BuildConfig.DEBUG && BuildConfig.APPLICATION_ID == "com.erikaai.mirage")
        check(!BuildConfig.PLAY_CHECKOUT && !BuildConfig.EXPERIMENTAL_LANGUAGE_MODEL)
        check(BuildConfig.MAPS_API_KEY.isEmpty() && BuildConfig.MIRAGE_API_BASE.isEmpty())
        if (name == "simulation") {
            // Use the same on-device saved pin flow as NativeStopAcceptanceTest, with an ocean fixture.
            val pin = SavedScenario("service-test-pin", "Test pin", "SNAP", 1L, false,
                null, "", LatLng(0.25, 0.25), "Test pin", TravelMode.DRIVE,
                emptyMap(), Realism.REALISTIC, null, emptyList())
            PrefsScenarioStore(context).save(listOf(pin))
        }
        val activity = ActivityScenario.launch(MainActivity::class.java)
        try {
            check(device.findObject(UiSelector().description("Saved plans")).waitForExists(25_000)) {
                "Mirage planner did not open"
            }
            val path = "/sdcard/Download/mirage-$name"
            device.executeShellCommand("touch $path.ready")
            await("host recorder", 18_000) {
                device.executeShellCommand("ls $path.go").trim() == "$path.go"
            }
            body()
            SystemClock.sleep(2400)
        } finally {
            activity.close()
        }
    }

    @Test fun microphone() = record("microphone") {
        val title = "Mirage microphone is on"
        val microphone = UiSelector().description("Speak destination")
        val button = device.findObject(microphone)
        check(button.waitForExists(10_000))
        val originalBounds = button.bounds
        tap(microphone)
        allowAfterDisclosure("Use the microphone?")
        await("on-device listening", 45_000) { VoiceState.state.value.listening && PlannerSpeech.state.value.active }
        check(device.findObject(UiSelector().textStartsWith("Listening")).waitForExists(5000))
        showNotification(title)
        check(VoiceState.state.value.listening && PlannerSpeech.state.value.active)
        val done = device.findObject(UiSelector().descriptionContains("Done speaking"))
        if (done.waitForExists(1200)) {
            check(done.click())
        } else {
            // The planner reuses its microphone button as the Done control during dictation.
            check(device.click(originalBounds.centerX(), originalBounds.centerY()))
        }
        await("dictation stopped") {
            !PlannerSpeech.state.value.active && !VoiceState.state.value.listening && !active(title)
        }
        check(button.waitForExists(8000))
    }

    @Test fun journey() = record("journey") {
        val title = "Recording real journey"
        tap("Recordings")
        tap("Record real journey")
        allowAfterDisclosure("Allow location and start recording?")
        await("GPS samples from emulator", 38_000) {
            RecordingController.realRecording && (RecordingController.state.value.active?.sampleCount ?: 0) >= 2
        }
        val count = checkNotNull(RecordingController.state.value.active).sampleCount
        showNotification(title, fromHome = true)
        await("continued recording") { (RecordingController.state.value.active?.sampleCount ?: 0) > count }
        if (!device.findObject(UiSelector().text("Stop and save")).waitForExists(2500)) tap("● Recording")
        tap("Stop and save")
        await("saved track and ended service") {
            !RecordingController.recording && RecordingController.state.value.active == null &&
                RecordingController.state.value.error == null && !active(title)
        }
        check(device.findObject(UiSelector().text("Replay")).waitForExists(10_000))
    }

    @Test fun simulation() = record("simulation") {
        val title = "Mirage — simulating location"
        tap(UiSelector().description("Saved plans"))
        tap(UiSelector().description("Load Test pin"))
        tap("Start at “Test pin”")
        await("running simulation") { MockState.status.value.running }
        showNotification(title)
        check(MockState.status.value.running)
        tap("Stop")
        await("simulation stopped") {
            !MockState.status.value.running && !MockState.status.value.starting && !active(title)
        }
        check(device.findObject(UiSelector().textContains("SIMULATION OFF")).waitForExists(10_000))
    }
}
