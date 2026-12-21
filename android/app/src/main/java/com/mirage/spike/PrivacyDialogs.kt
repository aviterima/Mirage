package com.mirage.spike

import android.text.Html
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag

@Composable
internal fun PermissionExplanation(
    title: String,
    message: String,
    onContinue: () -> Unit,
    onSkip: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onSkip,
        title = { Text(title) },
        text = { Text(message, Modifier.verticalScroll(rememberScrollState())) },
        confirmButton = { TextButton(onClick = onContinue) { Text("Continue") } },
        dismissButton = { TextButton(onClick = onSkip) { Text("Skip for now") } },
    )
}

@Composable
internal fun MicrophoneExplanation(onContinue: () -> Unit, onSkip: () -> Unit) {
    PermissionExplanation(
        title = "Use the microphone?",
        message = "Mirage turns speech into text on this device. A search or route can send those words to ErikaAI and map providers. Tap Done speaking to finish, or skip and type instead.",
        onContinue = onContinue,
        onSkip = onSkip,
    )
}

@Composable
internal fun MiragePrivacyDialog(onClose: () -> Unit) {
    val assets = LocalContext.current.assets
    val policy = remember(assets) {
        // Read the bundled public policy offline. No WebView, network loads or active links.
        val html = assets.open("mirage_privacy.html").bufferedReader().use { it.readText() }
        val body = html.substringAfter("<body>").substringBefore("</body>")
            .replace(Regex("(?is)<nav\\b[^>]*>.*?</nav>"), "")
            .replace(Regex("""<a href="(https://[^"]+)">([^<]+)</a>"""), "$2 ($1)")
        Html.fromHtml(body, Html.FROM_HTML_MODE_LEGACY).toString().trim()
    }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text("Privacy policy") },
        text = {
            SelectionContainer {
                Text(policy, Modifier.testTag("privacyPolicy").verticalScroll(rememberScrollState()))
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text("Close") } },
    )
}
