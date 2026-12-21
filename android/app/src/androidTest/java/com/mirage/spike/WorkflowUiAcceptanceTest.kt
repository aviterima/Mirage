package com.mirage.spike

import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.UiDevice
import com.mirage.spike.engine.*
import com.mirage.spike.store.*
import org.junit.*
import org.junit.Assert.*
import java.io.File

/** Executes the current Activity on an API 34 Google APIs emulator.
 * Missing composition actions are expected acceptance failures, not skipped tests.
 */
class WorkflowUiAcceptanceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private lateinit var activity: ActivityScenario<MainActivity>
    private val inst get() = InstrumentationRegistry.getInstrumentation()
    private val context get() = inst.targetContext
    private val device get() = UiDevice.getInstance(inst)
    private fun snap(id: String, name: String, point: LatLng) = SavedScenario(
        id, name, "SNAP", 1L, false, null, "", point, name,
        TravelMode.DRIVE, emptyMap(), Realism.REALISTIC, null, emptyList())

    @Before fun launch() {
        context.stopService(Intent(context, MockLocationService::class.java))
        context.getSharedPreferences("mirage_recovery",android.content.Context.MODE_PRIVATE).edit().clear().commit()
        MockState.reset(); LiveSession.clear(); PlaybackSource.clearQueue()
        PlaybackSource.paused = false; PlaybackSource.signal = Signal.GOOD
        val home = snap("fixture-home", "Fixture Home", LatLng(33.50, -112.0))
            .copy(aliases = listOf("My house"))
        val office = snap("fixture-office", "Fixture Office", LatLng(33.60, -112.1))
        val route = home.copy(id = "fixture-route", name = "Fixture commute", kind = "ROUTE",
            start = home.dest, startName = home.name, dest = office.dest, destName = office.name)
        val itinerary = route.copy(id = "fixture-day", name = "Fixture day", kind = "ITINERARY",
            stops = listOf(
                SavedStop("First", 33.6, -112.1, 15, TravelMode.WALK, 3f),
                SavedStop("Second", 33.7, -112.2, 30, TravelMode.DRIVE, 45f),
                SavedStop("Third", 33.8, -112.3, 45, TravelMode.BIKE, 12f)))
        PrefsScenarioStore(context).save(listOf(home, office, route, itinerary))
        device.executeShellCommand("pm grant ${BuildConfig.APPLICATION_ID} android.permission.ACCESS_FINE_LOCATION")
        device.executeShellCommand("pm grant ${BuildConfig.APPLICATION_ID} android.permission.ACCESS_COARSE_LOCATION")
        device.executeShellCommand("pm grant ${BuildConfig.APPLICATION_ID} android.permission.POST_NOTIFICATIONS")
        device.executeShellCommand("appops set ${BuildConfig.APPLICATION_ID} android:mock_location allow")
        device.executeShellCommand("am force-stop com.google.android.apps.nexuslauncher")
        activity = ActivityScenario.launch(MainActivity::class.java)
        compose.waitUntil(15_000) {
            compose.onAllNodesWithContentDescription("Saved plans").fetchSemanticsNodes().isNotEmpty()
        }
    }
    @After fun close() {
        println("ACCEPTANCE final status: " + MockState.status.value)
        screenshot("final-" + System.currentTimeMillis())
        context.stopService(Intent(context, MockLocationService::class.java))
        if (::activity.isInitialized) activity.close()
        context.getSharedPreferences("mirage_recovery",android.content.Context.MODE_PRIVATE).edit().clear().commit()
        MockState.reset(); LiveSession.clear(); PlaybackSource.clearQueue()
    }
    private fun screenshot(name: String) {
        compose.waitForIdle()
        device.waitForIdle()
        assertEquals("No system dialog may cover the app", BuildConfig.APPLICATION_ID, device.currentPackageName)
        device.executeShellCommand("mkdir -p /sdcard/Download/mirage-acceptance")
        device.executeShellCommand("screencap -p /sdcard/Download/mirage-acceptance/" + name + ".png")
    }
    private fun saved() {
        compose.onNodeWithContentDescription("Saved plans").performClick()
        compose.onNode(hasText("Fixture Home") and hasAnyAncestor(isDialog())).assertIsDisplayed()
    }
    private fun loadHome() {
        saved()
        compose.onNodeWithContentDescription("Load Fixture Home").performClick()
        compose.onNodeWithText("Start at “Fixture Home”").performClick()
        compose.waitUntil(20_000) { MockState.status.value.running }
    }

    @Test fun uc08_savedCollectionIsVisible() {
        saved()
        compose.onNode(hasText("Fixture Office") and hasAnyAncestor(isDialog())).assertIsDisplayed()
        compose.onNode(hasText("Fixture commute") and hasAnyAncestor(isDialog())).assertIsDisplayed()
        screenshot("uc08-saved-list")
    }

    @Test fun uc10_savedSnapProvidesBothEndpointActions() {
        saved(); compose.onNode(hasText("Fixture Home") and hasAnyAncestor(isDialog())).performClick(); screenshot("uc10-endpoint-actions")
        compose.onNodeWithText("Use as start", ignoreCase = true).assertIsDisplayed()
        compose.onNodeWithText("Use as destination", ignoreCase = true).assertIsDisplayed()
    }

    @Test fun uc21_savedRouteProvidesItineraryComposition() {
        saved(); compose.onNode(hasText("Fixture commute") and hasAnyAncestor(isDialog())).performClick(); screenshot("uc21-composition")
        compose.onNodeWithText("Add to itinerary", ignoreCase = true).performScrollTo().assertIsDisplayed()
    }

    @Test fun savedSnapsBuildBothRouteEndpoints() {
        saved()
        compose.onNode(hasText("Fixture Home") and hasAnyAncestor(isDialog())).performClick()
        compose.onNodeWithText("Use as start").performScrollTo().performClick()
        saved()
        compose.onNode(hasText("Fixture Office") and hasAnyAncestor(isDialog())).performClick()
        compose.onNodeWithText("Use as destination").performScrollTo().performClick()
        compose.onNode(hasSetTextAction() and hasText("Fixture Home")).assertIsDisplayed()
        compose.onNode(hasSetTextAction() and hasText("Fixture Office")).assertIsDisplayed()
        screenshot("saved-snaps-route-endpoints")
    }

    private fun pickPlannerPlace(buttonTag: String, id: String, query: String? = null, expectedFilter: String? = null) {
        compose.onNodeWithTag(buttonTag).performScrollTo().performClick()
        val sheet = compose.onNodeWithTag("plannerSavedPlaces")
        // The IME and modal window can still be moving after Compose is idle.
        // Require the actual sheet to become visible, not just its semantics node.
        compose.waitUntil(10_000) {
            try { sheet.assertIsDisplayed(); true } catch (_: AssertionError) { false }
        }
        sheet.assertIsDisplayed()
        compose.onNodeWithTag("plannerSavedPlace-fixture-route").assertDoesNotExist()
        if (expectedFilter != null) {
            compose.onNodeWithTag("plannerSavedPlaceSearch").assertTextContains(expectedFilter)
            compose.onNodeWithTag("plannerSavedPlace-$id").assertDoesNotExist()
        }
        if (query != null) compose.onNodeWithTag("plannerSavedPlaceSearch").performTextReplacement(query)
        compose.onNodeWithTag("plannerSavedPlace-$id").assertIsDisplayed().performClick()
        compose.onNodeWithTag("plannerSavedPlaces").assertDoesNotExist()
        assertFalse(MockState.status.value.running)
        assertNull(LiveSession.plan)
    }

    private fun savePlannerAndReopen(name: String): SavedScenario {
        compose.onNodeWithContentDescription("Saved plans").performScrollTo().performClick()
        compose.onNodeWithTag("savedPlanName").performTextReplacement(name)
        compose.onNode(hasText("Save") and hasAnyAncestor(isDialog())).performScrollTo().performClick()
        compose.waitUntil(5_000) { PrefsScenarioStore(context).load().any { it.name == name } }
        val stored = PrefsScenarioStore(context).load().first { it.name == name }
        compose.onNodeWithContentDescription("Load $name").performScrollTo().performClick()
        assertFalse(MockState.status.value.running)
        assertNull(LiveSession.plan)
        return stored
    }

    @Test fun newRouteSelectsHomeAtDestinationAndCancelPreservesDraft() {
        pickPlannerPlace("plannerSavedStart", "fixture-office")
        pickPlannerPlace("plannerSavedDestination", "fixture-home", "My house")
        compose.onNodeWithTag("plannerStartInput").assertTextContains("Fixture Office")
        compose.onNodeWithTag("plannerDestinationInput").assertTextContains("Fixture Home")

        compose.onNodeWithTag("plannerSavedDestination").performScrollTo().performClick()
        compose.onNodeWithTag("plannerSavedPlaceSearch").performTextInput("Office")
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithTag("plannerStartInput").assertTextContains("Fixture Office")
        compose.onNodeWithTag("plannerDestinationInput").assertTextContains("Fixture Home")

        val stored = savePlannerAndReopen("New route home")
        assertEquals("ROUTE", stored.kind)
        assertEquals(LatLng(33.60, -112.1), stored.start)
        assertEquals(LatLng(33.50, -112.0), stored.dest)
        assertEquals("Fixture Home", stored.destName)
        compose.onNodeWithTag("plannerDestinationInput").performScrollTo().assertTextContains("Fixture Home")
        screenshot("planner-new-route-saved-home")
    }

    @Test fun newItineraryAddsSavedHomeAfterOfficeAndReopensWithoutStarting() {
        compose.onNodeWithText("Itinerary").performClick()
        pickPlannerPlace("plannerSavedStart", "fixture-home")
        pickPlannerPlace("plannerSavedStop", "fixture-office")
        compose.onNodeWithContentDescription("Reorder stop 1: Fixture Office").performScrollTo().assertIsDisplayed()
        pickPlannerPlace("plannerSavedStop", "fixture-home")
        compose.onNodeWithContentDescription("Reorder stop 1: Fixture Office").performScrollTo().assertIsDisplayed()
        compose.onNodeWithContentDescription("Reorder stop 2: Fixture Home").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Start itinerary").assertIsDisplayed()
        val stored = savePlannerAndReopen("New day home")
        assertEquals("ITINERARY", stored.kind)
        assertEquals(LatLng(33.50, -112.0), stored.start)
        assertEquals(listOf("Fixture Office", "Fixture Home"), stored.stops.map { it.name })
        assertEquals(listOf(33.60, 33.50), stored.stops.map { it.lat })
        compose.onNodeWithContentDescription("Reorder stop 2: Fixture Home").performScrollTo().assertIsDisplayed()
        screenshot("planner-new-itinerary-saved-home")
    }

    @Test fun typingSavedAliasOffersHomeInNewDestinationField() {
        pickPlannerPlace("plannerSavedStart", "fixture-office")
        compose.onNodeWithTag("plannerDestinationInput").performScrollTo().performClick().performTextInput("my house")
        // Wait for the system keyboard before scrolling to and tapping its result.
        // Compose idleness alone does not wait for the IME window to open.
        compose.waitUntil(5_000) {
            var keyboardVisible = false
            activity.onActivity { keyboardVisible = it.window.decorView.rootWindowInsets
                ?.isVisible(android.view.WindowInsets.Type.ime()) == true }
            keyboardVisible
        }
        compose.waitForIdle()
        compose.onNodeWithTag("plannerSavedSuggestion-fixture-home").performScrollTo().assertIsDisplayed().performClick()
        compose.onNodeWithTag("plannerStartInput").assertTextContains("Fixture Office")
        compose.onNodeWithTag("plannerDestinationInput").assertTextContains("Fixture Home")
        compose.onNodeWithTag("plannerSavedSuggestion-fixture-home").assertDoesNotExist()
        assertFalse(MockState.status.value.running)
        assertNull(LiveSession.plan)
        screenshot("planner-saved-home-typeahead")
    }

    @Test fun planningActionsRemainVisibleAndDraftRestoresWithoutStarting() {
        saved()
        compose.onNodeWithContentDescription("Load Fixture day").performScrollTo().performClick()
        compose.onNodeWithText("Start itinerary").assertIsDisplayed()
        compose.onNodeWithTag("plannerDestinationInput").performScrollTo().assertIsDisplayed()
        compose.waitUntil(5000) {
            TripRecovery.plannerSnapshot()?.scenario?.stops?.map { it.name } == listOf("First", "Second", "Third")
        }
        screenshot("planner-unobstructed")
        activity.close()
        activity=ActivityScenario.launch(MainActivity::class.java)
        // Current planner snapshots reopen for editing without starting playback.
        // The recovery dialog remains for interrupted live trips and legacy drafts.
        compose.onNodeWithText("Restore your previous trip?").assertDoesNotExist()
        assertFalse(MockState.status.value.running)
        compose.onNodeWithContentDescription("Reorder stop 1: First").performScrollTo().assertIsDisplayed()
        compose.onNodeWithContentDescription("Reorder stop 2: Second").performScrollTo().assertIsDisplayed()
        compose.onNodeWithContentDescription("Reorder stop 3: Third").performScrollTo().assertIsDisplayed()
        assertEquals(listOf(15, 30, 45), TripRecovery.plannerSnapshot()?.scenario?.stops?.map { it.dwellMinutes })
        assertFalse(MockState.status.value.running)
        assertNull(LiveSession.plan)
    }

    @Test fun longItineraryAndLargerTextKeepAddFieldAbovePlaybackControls() {
        val store=PrefsScenarioStore(context)
        val base=store.load().first{it.id=="fixture-day"}
        store.save(store.load()+base.copy(id="long-day",name="Long day",createdAt=2,
            stops=(1..24).map{SavedStop("Stop $it",33.5+it*0.001,-112.0,15,TravelMode.WALK,3f)}))
        try {
            device.executeShellCommand("settings put system font_scale 1.3")
            activity.recreate()
            compose.waitUntil(15000){compose.onAllNodesWithContentDescription("Saved plans").fetchSemanticsNodes().isNotEmpty()}
            compose.waitUntil(15000) {
                var enlarged = false
                activity.onActivity { enlarged = it.resources.configuration.fontScale >= 1.29f }
                enlarged
            }
            compose.onNodeWithContentDescription("Saved plans").performClick()
            compose.onNodeWithContentDescription("Load Long day").performScrollTo().performClick()
            val modeLabels = listOf("Place", "Route", "Itinerary").map { label ->
                compose.onNodeWithText(label, useUnmergedTree = true).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            }
            assertTrue("Enlarged planner mode labels must not overlap",
                modeLabels[0].right < modeLabels[1].left && modeLabels[1].right < modeLabels[2].left)
            // Capture while the enlarged configuration is active, before finally resets it.
            screenshot("large-text-planner-modes")
            compose.onNodeWithText("Suggest order").performScrollTo().performClick()
            compose.onNodeWithText("24. Stop 24").performScrollTo().assertIsDisplayed()
            compose.onNodeWithText("Keep current order").performClick()
            val add=compose.onNodeWithTag("plannerDestinationInput")
            add.performScrollTo().assertIsDisplayed()
            val action=compose.onNodeWithText("Start itinerary")
            action.assertIsDisplayed()
            assertTrue(add.fetchSemanticsNode().boundsInRoot.bottom <= action.fetchSemanticsNode().boundsInRoot.top)
            add.performClick()
            add.performTextInput("Library")
            val input=compose.onNodeWithTag("plannerDestinationInput").assertTextContains("Library")
            // Text injection does not guarantee that the platform IME has opened.
            // Tap the actual editor and capture it before checking the real insets and bounds.
            input.performClick()
            screenshot("large-text-keyboard-before-check")
            compose.waitUntil(15000) {
                var imeVisible=false
                activity.onActivity { imeVisible=it.window.decorView.rootWindowInsets.isVisible(android.view.WindowInsets.Type.ime()) }
                val field=input.fetchSemanticsNode().boundsInRoot
                val footer=compose.onNodeWithTag("plannerFooter").fetchSemanticsNode().boundsInRoot
                imeVisible && field.height>0 && field.top>=0 && field.bottom<=footer.top
            }
            input.assertIsDisplayed()
            assertTrue("Keyboard must not let the footer cover the input",input.fetchSemanticsNode().boundsInRoot.bottom<=compose.onNodeWithTag("plannerFooter").fetchSemanticsNode().boundsInRoot.top)
            screenshot("large-text-keyboard-planner")
            device.pressBack()
            // Saved deliberately carries the unfinished address filter. Change that
            // filter explicitly before choosing Home; keep the same layout assertions.
            pickPlannerPlace("plannerSavedStop", "fixture-home", query = "Home", expectedFilter = "Library")
            compose.onNodeWithContentDescription("Reorder stop 25: Fixture Home").performScrollTo().assertIsDisplayed()
            compose.onNodeWithText("Start itinerary").assertIsDisplayed()
            screenshot("large-text-saved-stop-after-filter")
            assertFalse(MockState.status.value.running)
        } catch (failure: Throwable) {
            // Font restoration recreates the Activity, so preserve any failing
            // large-text/IME layout before finally removes that evidence.
            runCatching { screenshot("large-text-failure-before-font-reset") }
            throw failure
        } finally {device.executeShellCommand("settings put system font_scale 1.0")}
    }

    @Test fun savedBrowserFiltersFavoritesAndOffersRecoverableDeletion() {
        saved()
        compose.onNodeWithContentDescription("Options for Fixture Home").performScrollTo().performClick()
        compose.onNodeWithText("Add favorite").performClick()
        compose.onNodeWithText("Favorites").performClick()
        compose.onNodeWithText("★ Fixture Home").assertIsDisplayed()
        compose.onNodeWithText("Fixture Office").assertDoesNotExist()
        compose.onNodeWithContentDescription("Options for Fixture Home").performClick()
        compose.onNodeWithText("Delete").performClick()
        compose.onNodeWithText("Undo library change").performClick()
        compose.onNodeWithText("★ Fixture Home").assertIsDisplayed()
    }

    @Test fun swapButtonReversesTheVisibleRouteFields() {
        saved()
        compose.onNodeWithContentDescription("Load Fixture commute").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Swap start and destination").performClick()
        val home = compose.onNode(hasSetTextAction() and hasText("Fixture Home")).fetchSemanticsNode().boundsInRoot
        val office = compose.onNode(hasSetTextAction() and hasText("Fixture Office")).fetchSemanticsNode().boundsInRoot
        assertTrue("Office should now be above Home", office.top < home.top)
        screenshot("route-swapped")
        compose.onNodeWithContentDescription("Swap start and destination").performClick()
        assertTrue(compose.onNode(hasSetTextAction() and hasText("Fixture Home")).fetchSemanticsNode().boundsInRoot.top <
            compose.onNode(hasSetTextAction() and hasText("Fixture Office")).fetchSemanticsNode().boundsInRoot.top)
    }

    @Test fun dragStopThenSaveAndReloadPreservesNewOrder() {
        saved()
        compose.onNodeWithContentDescription("Load Fixture day").performScrollTo().performClick()
        val first = compose.onNodeWithContentDescription("Reorder stop 1: First")
        val second = compose.onNodeWithContentDescription("Reorder stop 2: Second")
        val third = compose.onNodeWithContentDescription("Reorder stop 3: Third")
        // Bring the third handle into view so the first-to-second gesture has
        // a full row below its destination and does not request edge scrolling.
        third.performScrollTo().assertIsDisplayed()
        first.assertIsDisplayed()
        second.assertIsDisplayed()
        screenshot("itinerary-before-drag")
        val dy = second.fetchSemanticsNode().boundsInRoot.center.y - first.fetchSemanticsNode().boundsInRoot.center.y
        first.performTouchInput { swipe(center, center + androidx.compose.ui.geometry.Offset(0f, dy), 600) }
        compose.onNodeWithContentDescription("Reorder stop 1: Second").assertExists().assertIsDisplayed()
        val movedFirst = compose.onNodeWithContentDescription("Reorder stop 2: First").assertExists()
        compose.onNodeWithContentDescription("Reorder stop 3: Third").assertExists()
        movedFirst.performScrollTo().assertIsDisplayed()
        screenshot("itinerary-dragged")
        // The same handle offers a tap menu for people who prefer buttons to dragging.
        movedFirst.performClick()
        compose.onNodeWithText("Move up").assertIsDisplayed()
        compose.onNodeWithText("Move down").performClick()
        compose.onNodeWithContentDescription("Reorder stop 3: First").performScrollTo().assertIsDisplayed()
        compose.onNodeWithContentDescription("Saved plans").performScrollTo().assertIsDisplayed()
        saved()
        compose.onNodeWithTag("savedPlanName").performTextReplacement("Reordered fixture")
        compose.onNodeWithText("Save", useUnmergedTree = false).performClick()
        compose.waitUntil(5_000) { PrefsScenarioStore(context).load().any { it.name == "Reordered fixture" } }
        val stored = PrefsScenarioStore(context).load().first { it.name == "Reordered fixture" }
        assertEquals(listOf("Second", "Third", "First"), stored.stops.map { it.name })
        assertEquals(15, stored.stops.last().dwellMinutes)
        assertEquals(TravelMode.WALK, stored.stops.last().mode)
        compose.onNodeWithContentDescription("Load Reordered fixture").performScrollTo().performClick()
        compose.onNodeWithContentDescription("Reorder stop 1: Second").performScrollTo().assertIsDisplayed()
        compose.onNodeWithContentDescription("Reorder stop 3: First").performScrollTo().assertIsDisplayed()
    }

    @Test fun savedRouteCompositionPromptsForDisconnectedLeg() {
        saved()
        compose.onNode(hasText("Fixture commute") and hasAnyAncestor(isDialog())).performClick()
        compose.onNodeWithText("Add to itinerary").performScrollTo().performClick()
        saved()
        compose.onNode(hasText("Fixture commute") and hasAnyAncestor(isDialog())).performClick()
        compose.onNodeWithText("Add to itinerary").performScrollTo().performClick()
        compose.onNodeWithText("Connect these routes?").assertIsDisplayed()
        screenshot("route-connector-confirmation")
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Saved plans").assertIsDisplayed()
    }

    @Test fun uc11_snapStartsAndProviderAcceptanceBecomesFresh() {
        loadHome()
        compose.waitUntil(20_000) {
            val s = MockState.status.value
            val now = System.currentTimeMillis()
            s.running && s.lastFixMillis > 0 && s.lastFusedFixMillis > 0 &&
                now - s.lastFixMillis < 5000 && now - s.lastFusedFixMillis < 5000
        }
        assertEquals(33.50, MockState.status.value.lat, 0.001)
        screenshot("uc11-snap-output")
    }

    @Test fun uc32_liveMapHasSeventyFivePercentClearHeight() {
        loadHome()
        val top = compose.onNodeWithTag("liveStatus").fetchSemanticsNode().boundsInRoot
        val bottom = compose.onNodeWithTag("liveControls").fetchSemanticsNode().boundsInRoot
        val root = compose.onRoot().fetchSemanticsNode().boundsInRoot
        val generousClearFraction = (bottom.top - top.bottom) / root.height
        println("ACCEPTANCE uc32 clear-height fraction: " + generousClearFraction)
        screenshot("uc32-live-map")
        assertTrue("Clear map height is only " + generousClearFraction,
            generousClearFraction >= 0.75f)
    }

}

