package dev.chirp.android

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics

/** "Press Send after dictating": Off, Always, or in chat apps only (the apps set to the Chat style). Read at each dictation. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun AutoEnterSettings() {
    val store = SettingsStore(LocalContext.current)
    var mode by remember { mutableStateOf(store.autoEnter) }
    // The group's eyebrow says "Press Send" and its caption carries the explanation, so only the choice is left;
    // the full "Press Send after dictating" stays as the control's accessibility label.
    val title = stringResource(R.string.auto_enter_title)
    val labels = AutoEnterMode.entries.associateWith { stringResource(it.label) }
    dev.chirp.android.ui.ChoiceChips(AutoEnterMode.entries, mode, { labels.getValue(it) }, Modifier.semantics { contentDescription = title }) { mode = it; store.autoEnter = it }
}
