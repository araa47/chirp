package dev.chirp.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.material3.adaptive.layout.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.LifecycleResumeEffect
import dev.chirp.android.ui.ChirpTokens
import dev.chirp.android.ui.HomePalette
import dev.chirp.android.ui.LocalHomePalette
import dev.chirp.android.ui.homePalette
import dev.chirp.android.ui.LocalChirpRoles
import dev.chirp.android.ui.Ripple
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext

/**
 * Calendar day groups for Home, including midnight, time zone, DST and year boundaries, in the device's time zone:
 * Today, Yesterday, then the localized date. History and the detail keep their own presentations.
 */
internal fun notesGroup(now: Long, time: Long, zone: ZoneId = ZoneId.systemDefault()): UiText {
    val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
    val date = Instant.ofEpochMilli(time).atZone(zone).toLocalDate()
    return when (ChronoUnit.DAYS.between(date, today)) {
        in Long.MIN_VALUE..0L -> UiText.Res(R.string.notes_library_group_today)
        1L -> UiText.Res(R.string.notes_library_group_yesterday)
        else -> UiText.Raw(date.format(DateTimeFormatter.ofPattern(
            if (date.year == today.year) "d MMMM" else "d MMMM yyyy", Locale.getDefault())))
    }
}

/** Home's row time: a localized clock time (the system's 12/24-hour choice) on the note's last edit. */
internal fun noteClock(context: android.content.Context, time: Long): String =
    android.text.format.DateFormat.getTimeFormat(context).format(java.util.Date(time))

/** Days until a note in Recently Deleted is deleted for good: 30 after it was deleted, never negative (iOS `RecentlyDeletedCopy`). */
internal fun notesDaysLeft(deletedAt: Long, now: Long): Int = (NotesSessions.TRASH_DAYS - ((now - deletedAt).coerceAtLeast(0) / 86_400_000L).toInt()).coerceAtLeast(0)

@Composable
internal fun notesDuration(seconds: Double): String {
    val count = if (seconds < 60) seconds.toInt().coerceAtLeast(0) else (seconds / 60).toInt()
    return pluralStringResource(if (seconds < 60) R.plurals.notes_duration_seconds else R.plurals.notes_duration_minutes, count, count)
}

/** Highlight every match (including a title match), without copying note text into semantics or logs. */
@Composable
internal fun highlightedNote(text: String, query: String): AnnotatedString {
    val needle = query.trim()
    val style = SpanStyle(background = MaterialTheme.colorScheme.tertiaryContainer, color = MaterialTheme.colorScheme.onTertiaryContainer,
        fontWeight = FontWeight.SemiBold)
    return remember(text, needle, style) {
        val builder = AnnotatedString.Builder(text)
        if (needle.isNotEmpty()) {
            var at = text.indexOf(needle, ignoreCase = true)
            while (at >= 0) {
                builder.addStyle(style, at, at + needle.length)
                at = text.indexOf(needle, at + needle.length, ignoreCase = true)
            }
        }
        builder.toAnnotatedString()
    }
}

/** A restrained uppercase day heading over the Home list; "Recording" and "Paused" borrow the same voice. */
@Composable
private fun DayHeader(text: String, modifier: Modifier = Modifier) {
    val home = LocalHomePalette.current
    // The observable locale, so a locale change restyles the headings instead of keeping the stale casing.
    val locale = androidx.compose.ui.platform.LocalLocale.current.platformLocale
    Text(text.uppercase(locale), modifier.padding(start = 16.dp, top = 24.dp, bottom = 8.dp).semantics { heading() },
        style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold, letterSpacing = 1.2.sp), color = home.muted)
}

/**
 * Notes is the app's starting point. The live model owns the microphone; the reader can open and edit other documents
 * without moving it. Both share the same library/index. Query, selection and list position survive pane and tab changes.
 */
@OptIn(ExperimentalMaterial3AdaptiveApi::class, androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
internal fun NotesLibraryScreen(
    live: NotesModel, reader: NotesModel,
    record: (String?) -> Unit, copy: (NotesModel) -> Unit, share: (NotesModel) -> Unit, save: (NotesModel) -> Unit,
    act: (DictationAction) -> Unit, state: SetupState? = null, connection: () -> Unit = {}, dictate: () -> Unit = {},
    now: () -> Long = System::currentTimeMillis,
    initialDetail: Boolean = false,
) {
    val searchFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    var searchRequest by remember { mutableIntStateOf(0) }
    val setup = state?.let { dev.chirp.android.shell.setupProgress(it.paired, it.mic, it.inputEnabled, it.inputSelected,
        it.bubbleEnabled, it.inputMode == InputMode.OWN_KEYBOARD) }
    val library = live.library
    val context = LocalContext.current
    val resources = LocalResources.current
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    val snackbar = remember { SnackbarHostState() }
    val rows by (library?.index ?: remember { kotlinx.coroutines.flow.MutableStateFlow(emptyList<NotesIndexEntry>()) }).collectAsState()
    var query by rememberSaveable { mutableStateOf("") }
    var selected by rememberSaveable { mutableStateOf(if (initialDetail) live.document.uid else null) }
    var trash by rememberSaveable { mutableStateOf(false) }
    var selection by rememberSaveable { mutableStateOf(emptyList<String>()) }
    // Select mode from the ⋮ menu stays on with nothing chosen yet; a long-press enters it with that row chosen.
    var picking by rememberSaveable { mutableStateOf(false) }
    // The search field is revealed by More → Search notes and Ctrl+F, and stays until Back clears it.
    var searching by rememberSaveable { mutableStateOf(false) }
    val selecting = picking || selection.isNotEmpty()
    fun clearSelection() { selection = emptyList(); picking = false }
    var setupDismissed by rememberSaveable { mutableStateOf(SettingsStore(context).tryItDismissed) }
    var enabled by remember { mutableStateOf(library?.enabled == true) }
    var menu by remember { mutableStateOf(false) }
    var emptyTrash by remember { mutableStateOf(false) }
    var pendingRecord by remember { mutableStateOf<String?>(null) }
    var typedSelection by rememberSaveable { mutableStateOf<String?>(null) }
    var pendingNew by remember { mutableStateOf(false) }
    var restoreVersion by remember { mutableIntStateOf(0) }
    var hits by remember { mutableStateOf<List<NotesSearchHit>>(emptyList()) }
    var searched by remember { mutableStateOf("") }
    val list = rememberLazyListState()
    val trashList = rememberLazyListState()
    val liveId = live.document.uid
    val recording = live.state.active
    val shownModel = if (selected == liveId) live else reader
    val window = LocalWindowInfo.current.containerSize
    val width = with(LocalDensity.current) { window.width.toDp() }
    val twoPane = width >= 600.dp
    // Unselected, Home is one full-width area; a selection opens the side-by-side editor, with the third transcript pane at eligible widths.
    val detailWanted = selected != null && !trash
    val extraPane = width >= 1200.dp && window.width > window.height && detailWanted
    val directive = calculatePaneScaffoldDirective(currentWindowAdaptiveInfoV2()).copy(
        maxHorizontalPartitions = if (extraPane) 3 else if (twoPane && detailWanted) 2 else 1,
        maxVerticalPartitions = 1, horizontalPartitionSpacerSize = if (twoPane) 8.dp else 0.dp,
    )
    val value = calculateThreePaneScaffoldValue(directive.maxHorizontalPartitions, ListDetailPaneScaffoldDefaults.adaptStrategies(),
        ThreePaneScaffoldDestinationItem(if (detailWanted) ListDetailPaneScaffoldRole.Detail else ListDetailPaneScaffoldRole.List, selected))
    LifecycleResumeEffect(library) {
        enabled = library?.enabled == true
        scope.launch { withContext(Dispatchers.IO) { library?.refresh() } }
        onPauseOrDispose { live.keepSession(); reader.keepSession() }
    }
    // Searching the document and transcript happens on IO; cancellation prevents stale queries from replacing new ones.
    LaunchedEffect(query, rows, trash) {
        hits = if (query.isBlank() || trash) emptyList() else withContext(Dispatchers.IO) { library?.search(query).orEmpty() }
        searched = query
    }
    LaunchedEffect(selected) {
        selected?.takeIf { it != liveId && it != reader.document.uid }?.let { reader.open(it) }
    }
    // New search terms show their results from the top; the first value is the restored query, whose position is kept.
    LaunchedEffect(trash) { snapshotFlow { query }.drop(1).collect { (if (trash) trashList else list).scrollToItem(0) } }
    // The recording card joins the top of the list; keep it in view rather than leaving the list anchored on the row below.
    LaunchedEffect(recording, trash) { if (recording && !trash && list.firstVisibleItemIndex <= 1) list.scrollToItem(0) }
    fun open(id: String) { focus.clearFocus(); reader.keepSession(); selected = id }
    fun close() { shownModel.keepSession(); selected = null }
    fun revealSearch() { searching = true; searchRequest++ }
    // Back leaves the search the way it came: the query first, then the field. Earlier handlers (detail, trash, selection) keep precedence.
    BackHandler(searching && !trash && !selecting) { if (query.isNotBlank()) query = "" else searching = false }
    BackHandler(selected != null) { close() }
    BackHandler(trash) { trash = false; clearSelection() }
    BackHandler(selecting) { clearSelection() }
    suspend fun restore(ids: Collection<String>) {
        // restore() publishes the index from IO. Give returning rows fresh swipe state before they can reappear.
        restoreVersion++
        withContext(Dispatchers.IO) { ids.forEach { library?.restore(it) } }
    }
    fun delete(ids: List<String>) {
        val deletable = ids.filterNot { recording && it == liveId }
        if (deletable.isEmpty()) return
        deletable.forEach { RetranscribeGate.owner?.cancelRetranscribeFor(it); RetranscribeGate.rebuilds.remove(it) }
        if (selected in deletable) close()
        reader.keepSession(); live.keepSession()
        clearSelection()
        scope.launch {
            val deleted = withContext(Dispatchers.IO) { deletable.filter { library?.trash(it) == true } }
            if (deleted.isEmpty()) return@launch
            // Forget loaded copies, otherwise an edited copy could later resurrect a trashed record.
            if (reader.document.uid in deleted) reader.clear()
            if (!live.state.active && live.document.uid in deleted) live.clear()
            snackbar.currentSnackbarData?.dismiss()
            if (snackbar.showSnackbar(resources.getQuantityString(R.plurals.notes_library_deleted, deleted.size, deleted.size), resources.getString(R.string.notes_action_undo), duration = SnackbarDuration.Long) == SnackbarResult.ActionPerformed) {
                restore(deleted)
            }
        }
    }
    fun start(id: String?) {
        focus.clearFocus()
        if (recording && id == liveId) { live.stop(); return }
        if (recording && id != liveId) { if (id == null) pendingNew = true else pendingRecord = id; return }
        reader.keepSession(); record(id); selected = if (id == null) live.document.uid else id
    }
    fun newNote() {
        focus.clearFocus(); reader.newNote()
        trash = false; clearSelection(); query = ""
        selected = reader.document.uid; typedSelection = selected
    }
    AppShortcutActions(
        AppCommand.NewNote to { if (!trash) { newNote(); true } else false },
        AppCommand.Record to { if (!trash) { start(null); true } else false },
        AppCommand.Search to { if (selected != null) close(); revealSearch(); true },
        AppCommand.Escape to {
            when {
                pendingNew || pendingRecord != null -> { pendingNew = false; pendingRecord = null; true }
                emptyTrash -> { emptyTrash = false; true }
                menu -> { menu = false; true }
                searching && query.isNotBlank() -> { query = ""; true }
                searching -> { searching = false; true }
                selecting -> { clearSelection(); true }
                trash -> { trash = false; true }
                selected != null -> { close(); true }
                else -> false
            }
        },
    )
    LaunchedEffect(searchRequest) {
        if (searchRequest > 0) {
            // On the cover, the list and its search field must mount after closing the detail.
            withFrameNanos { }
            runCatching { searchFocus.requestFocus() }
        }
    }
    // A new recording/continued note can finish loading asynchronously; follow it once it owns the microphone.
    LaunchedEffect(live.document.uid, live.state.active) { if (live.state.active && selected != null && selected != typedSelection && (pendingRecord == null && !pendingNew)) selected = live.document.uid }
    if (pendingNew || pendingRecord != null) AlertDialog(onDismissRequest = { pendingNew = false; pendingRecord = null },
        title = { Text(stringResource(if (pendingNew) R.string.notes_library_new_recording_title else R.string.notes_library_continue_title)) },
        text = { Text(stringResource(R.string.notes_library_another_recording)) },
        confirmButton = { TextButton({
            val id = pendingRecord; val new = pendingNew; pendingNew = false; pendingRecord = null
            reader.keepSession()
            if (new) {
                live.stop()
                scope.launch { snapshotFlow { live.state.active }.first { !it }; record(null); selected = live.document.uid }
            } else { record(id); selected = id }
        }) { Text(stringResource(if (pendingNew) R.string.notes_library_stop_and_record else R.string.notes_library_stop_and_continue)) } },
        dismissButton = { TextButton({ pendingNew = false; pendingRecord = null }) { Text(stringResource(R.string.notes_action_cancel)) } })
    if (emptyTrash) AlertDialog(onDismissRequest = { emptyTrash = false }, title = { Text(stringResource(R.string.notes_library_empty_trash_title)) },
        text = { Text(stringResource(R.string.notes_library_empty_trash_message)) },
        confirmButton = { TextButton({ emptyTrash = false; scope.launch { withContext(Dispatchers.IO) { library?.emptyTrash() } }; clearSelection() }) { Text(stringResource(R.string.notes_library_delete_permanently)) } },
        dismissButton = { TextButton({ emptyTrash = false }) { Text(stringResource(R.string.notes_action_cancel)) } })
    val shown = if (trash) rows.filter { it.deleted && (query.isBlank() || it.title.contains(query.trim(), true) || it.snippet.contains(query.trim(), true)) }
        else if (query.isNotBlank()) hits.map { it.entry } else rows.filterNot { it.deleted }
    val currentTime = now()
    val deletedGroup = UiText.Res(R.string.notes_library_group_deleted)
    val primaryDescription = stringResource(if (!recording) R.string.notes_library_record_new else if (live.paused) R.string.notes_library_open_paused_recording else R.string.notes_library_open_current_recording)
    val home = homePalette()
    CompositionLocalProvider(LocalHomePalette provides home) {
    Surface(Modifier.fillMaxSize().semantics { testTagsAsResourceId = true }, color = MaterialTheme.colorScheme.background) {
        Box(Modifier.fillMaxSize().safeDrawingPadding()) {
            ListDetailPaneScaffold(directive, value,
                listPane = { AnimatedPane(Modifier.preferredWidth(320.dp)) {
                    Scaffold(containerColor = home.surface,
                        topBar = { Column(Modifier.fillMaxWidth().background(home.chrome)) {
                            // A stable header: the title never scrolls or collapses, and More stays in the same place in every state.
                            Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                                if (trash || selecting) IconButton({ if (selecting) clearSelection() else trash = false }) {
                                    Icon(painterResource(if (selecting) R.drawable.ic_close else R.drawable.ic_arrow_back), stringResource(if (selecting) R.string.notes_library_clear_selection else R.string.notes_library_back))
                                }
                                Text(if (selecting) pluralStringResource(R.plurals.notes_library_selected, selection.size, selection.size)
                                    else stringResource(if (trash) R.string.notes_library_trash else R.string.notes_library_title),
                                    Modifier.weight(1f), style = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.SemiBold),
                                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                                if (selecting) {
                                    if (trash) TextButton(enabled = selection.isNotEmpty(), onClick = { val ids = selection; clearSelection(); scope.launch { restore(ids) } }) { Text(stringResource(R.string.notes_library_restore)) }
                                    else IconButton({ delete(selection) }, enabled = selection.isNotEmpty()) { Icon(painterResource(R.drawable.ic_delete), stringResource(R.string.notes_library_delete_selected)) }
                                } else if (!trash) {
                                    val optionsLabel = stringResource(R.string.notes_library_options)
                                    Box {
                                        // The board's compact More: a quiet bordered pill at the header's trailing edge.
                                        // The accessible name keeps the library's established label for scripts and TalkBack.
                                        OutlinedButton({ menu = true }, Modifier.padding(end = 4.dp).heightIn(min = 48.dp)
                                            .semantics { contentDescription = optionsLabel }, shape = RoundedCornerShape(24.dp),
                                            border = androidx.compose.foundation.BorderStroke(1.dp, home.rule), contentPadding = PaddingValues(horizontal = 14.dp),
                                            colors = ButtonDefaults.outlinedButtonColors(contentColor = home.muted)) {
                                            Icon(painterResource(R.drawable.ic_more_vert), null, Modifier.size(18.dp))
                                            Text(stringResource(R.string.notes_library_more), Modifier.padding(start = 6.dp), style = MaterialTheme.typography.labelMedium, maxLines = 1)
                                        }
                                        DropdownMenu(menu, { menu = false }) {
                                            // The connection status moves off the bar into the overflow; its accessible name
                                            // keeps the library's established label for scripts and TalkBack.
                                            ConnectionMenuItem(state, connection)
                                            // While a note holds the microphone, the primary action opens it; a new recording stays deliberate, behind its confirmation.
                                            if (recording) DropdownMenuItem({ Column { Text(stringResource(R.string.notes_library_record_new)); Text(stringResource(R.string.notes_library_record_new_detail),
                                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) } },
                                                { menu = false; start(null) }, leadingIcon = { Icon(painterResource(R.drawable.ic_record), null) })
                                            DropdownMenuItem({ Text(stringResource(R.string.notes_library_search)) }, { menu = false; revealSearch() },
                                                leadingIcon = { Icon(painterResource(R.drawable.ic_search), null) })
                                            DropdownMenuItem({ Text(stringResource(R.string.notes_library_new_note)) }, { menu = false; newNote() },
                                                leadingIcon = { Icon(painterResource(R.drawable.ic_edit), null) })
                                            DropdownMenuItem({ Text(stringResource(R.string.scratchpad_short)) }, { menu = false; dictate() },
                                                leadingIcon = { Icon(painterResource(R.drawable.ic_scratchpad), null) })
                                            // Long-press a row does the same; the menu makes choosing several notes discoverable.
                                            DropdownMenuItem({ Text(stringResource(R.string.notes_library_select)) }, { menu = false; selected = null; picking = true },
                                                enabled = shown.isNotEmpty(), leadingIcon = { Icon(painterResource(R.drawable.ic_check_circle), null) })
                                            DropdownMenuItem({ Text(stringResource(R.string.notes_library_trash)) }, { menu = false; trash = true; selected = null; clearSelection() },
                                                leadingIcon = { Icon(painterResource(R.drawable.ic_delete), null) })
                                            DropdownMenuItem({ Text(stringResource(R.string.notes_editor_settings)) }, { menu = false
                                                context.startActivity(android.content.Intent(context, SetupActivity::class.java).putExtra("section", "notes")) },
                                                leadingIcon = { Icon(painterResource(R.drawable.ic_settings), null) })
                                        }
                                    }
                                }
                            }
                            // The field stays mounted while searching (and all through Recently Deleted) with its clear action at hand.
                            if (searching || trash) TextField(query, { query = it },
                                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp).focusRequester(searchFocus),
                                placeholder = { Text(stringResource(if (trash) R.string.notes_library_search_trash else R.string.notes_library_search)) },
                                leadingIcon = { Icon(painterResource(R.drawable.ic_search), null) },
                                trailingIcon = if (query.isEmpty()) null else ({ IconButton({ query = "" }) { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.notes_library_clear_search)) } }),
                                singleLine = true, shape = RoundedCornerShape(12.dp),
                                colors = TextFieldDefaults.colors(focusedContainerColor = home.surface, unfocusedContainerColor = home.surface,
                                    focusedIndicatorColor = home.rule, unfocusedIndicatorColor = home.rule))
                        } },
                        bottomBar = {
                            // One full-width primary action, inset below the list and above the navigation bar; the space it takes is
                            // reserved, so the last row stays reachable. Hidden only where it would mislead: Recently Deleted and selection.
                            if (!trash && !selecting) Surface(color = home.surface) {
                                Button({ if (recording) open(liveId) else start(null) },
                                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp).heightIn(min = 52.dp)
                                        .semantics { contentDescription = primaryDescription },
                                    shape = RoundedCornerShape(14.dp),
                                    colors = ButtonDefaults.buttonColors(containerColor = home.record, contentColor = home.onRecord)) {
                                    Icon(painterResource(if (recording) R.drawable.ic_note else R.drawable.ic_mic), null)
                                    // While a note holds the microphone, the primary action opens it — never silently stops it.
                                    Text(stringResource(if (!recording) R.string.notes_library_record_note else if (live.paused) R.string.notes_library_open_paused else R.string.notes_library_open_recording),
                                        Modifier.padding(start = 8.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        },
                    ) { padding ->
                        val largeText = LocalDensity.current.fontScale >= 1.5f
                        LazyColumn(Modifier.fillMaxSize().padding(padding).testTag("notes-library-list"), if (trash) trashList else list,
                            contentPadding = PaddingValues(top = 4.dp, bottom = 16.dp)) {
                            // Pinned in the list flow, not the top bar: it stays in reach while scrolling and never
                            // crowds the rows out of a 200%-font viewport.
                            val recordingHeader: @Composable () -> Unit = {
                                Column(Modifier.fillMaxWidth().background(home.surface).padding(horizontal = 16.dp, vertical = 12.dp)) {
                                    Text(stringResource(if (live.paused) R.string.notes_library_section_paused else R.string.notes_library_section_recording).uppercase(),
                                        Modifier.padding(bottom = 8.dp), style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold, letterSpacing = 1.2.sp),
                                        color = home.muted)
                                    RecordingNoteCard(live, { open(liveId) })
                                }
                            }
                            if (!trash && recording) {
                                // Large text can make a sticky card taller than the usable row viewport.
                                if (largeText) item(key = "recording", content = { recordingHeader() })
                                else stickyHeader(key = "recording", content = { recordingHeader() })
                            }
                            if (!trash && !setupDismissed && setup?.missing != null) item(key = "setup") {
                                SetupCard(setup, fix = { context.startActivity(android.content.Intent(context, SetupActivity::class.java).putExtra("section", setup.missing.section)) },
                                    dismiss = { setupDismissed = true; state?.tryIt = false; SettingsStore(context).tryItDismissed = true })
                            }
                            if (!trash && !enabled) item(key = "opt-out") {
                                Surface(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), shape = MaterialTheme.shapes.large, color = home.chrome) {
                                    Column(Modifier.padding(16.dp)) {
                                        Text(stringResource(R.string.notes_settings_enable_library), style = MaterialTheme.typography.titleMedium)
                                        Text(stringResource(R.string.notes_library_enable_detail), style = MaterialTheme.typography.bodyMedium)
                                        TextButton({ library?.enable(); enabled = true; live.keepSession() }) { Text(stringResource(R.string.notes_settings_enable_library)) }
                                    }
                                }
                            }
                            val grouped = shown.filterNot { !trash && recording && it.id == liveId }.groupBy { if (trash) deletedGroup else notesGroup(currentTime, it.updatedAt) }
                            grouped.forEach { (group, entries) ->
                                if (!trash) item(key = "group-$group") { DayHeader(group.text()) }
                                items(entries, key = { "${if (trash) "trash" else "note"}-${it.id}-$restoreVersion" }) { entry ->
                                    val select = {
                                        selection = if (entry.id in selection) selection - entry.id else selection + entry.id
                                    }
                                    NoteLibraryRow(entry, query, hits.firstOrNull { it.entry.id == entry.id }?.snippet ?: entry.snippet,
                                        selected == entry.id || entry.id in selection, selecting, trash, entry.id != entries.last().id,
                                        click = { if (trash || selecting) select() else open(entry.id) }, longClick = select,
                                        delete = { delete(listOf(entry.id)) }, restore = { scope.launch { restore(listOf(entry.id)) } }, now = currentTime)
                                }
                            }
                            if (trash && shown.isNotEmpty()) item(key = "trash-info") {
                                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp)) {
                                    Text(stringResource(R.string.notes_library_trash_info), Modifier.padding(horizontal = 8.dp),
                                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    if (!selecting) TextButton({ emptyTrash = true }, Modifier.padding(top = 16.dp).heightIn(min = 48.dp),
                                        colors = ButtonDefaults.textButtonColors(contentColor = LocalChirpRoles.current.record)) { Text(stringResource(R.string.notes_library_empty_trash)) }
                                }
                            }
                            if (shown.isEmpty() && !(recording && !trash && query.isBlank()) && (query.isBlank() || searched == query)) item(key = "empty") {
                                val state = when {
                                    trash -> "trash"; query.isBlank() -> "blank"; else -> "no-results"
                                }
                                LibraryEmpty(if (state == "trash") stringResource(R.string.notes_library_trash_empty_title) else if (state == "blank") stringResource(R.string.notes_library_blank_title) else stringResource(R.string.notes_library_no_results_title, query.trim()),
                                    stringResource(if (state == "trash") R.string.notes_library_trash_empty_detail else if (state == "blank") R.string.notes_library_blank_detail else R.string.notes_library_no_results_detail),
                                    glyph = query.isBlank(), modifier = Modifier.fillMaxWidth().padding(top = 48.dp)) {
                                    // First visit needs no second way to record: the primary button stays below the list.
                                    if (state == "no-results") TextButton({ query = "" }) { Text(stringResource(R.string.notes_library_clear_search)) }
                                }
                            }

                        }
                    }
                } },
                detailPane = { AnimatedPane {
                    if (selected != null && !trash) {
                        key(selected) {
                            if (shownModel.document.uid == selected) NotesScreen(shownModel, record = { start(selected) }, copy = { copy(shownModel) }, share = { share(shownModel) },
                                act = act, leave = { close() }, save = { save(shownModel) }, handleBack = false, back = ::close, externalTranscript = extraPane,
                                recordingElsewhere = live.takeIf { recording && shownModel !== live }, jumpToRecording = { open(liveId) },
                                deleteNote = { delete(listOf(shownModel.document.uid)) }, initiallyEditing = selected == typedSelection)
                            else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                if (reader.message != null) LibraryEmpty(stringResource(R.string.notes_library_open_failed_title), stringResource(R.string.notes_library_open_failed_detail), false,
                                    Modifier.verticalScroll(androidx.compose.foundation.rememberScrollState()).padding(24.dp)) {
                                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally)) {
                                        Button({ reader.message = null; reader.open(selected!!) }) { Text(stringResource(R.string.notes_library_try_again)) }
                                        TextButton(::close) { Text(stringResource(R.string.notes_library_back)) }
                                    }
                                }
                                else CircularProgressIndicator()
                            }
                        }
                    } else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        LibraryEmpty(stringResource(R.string.notes_library_detail_empty_title), stringResource(R.string.notes_library_detail_empty_detail), true, Modifier.widthIn(max = 360.dp).padding(24.dp)) {
                            Button(::newNote) { Text(stringResource(R.string.notes_library_new_note)) }
                        }
                    }
                } },
                extraPane = if (extraPane) ({ AnimatedPane { Surface(Modifier.fillMaxSize(), shape = MaterialTheme.shapes.large,
                    color = MaterialTheme.colorScheme.surfaceContainer) { TranscriptPane(shownModel, Modifier.fillMaxSize().padding(20.dp)) } } }) else null,
            )
            SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).padding(16.dp))
        }
    }
    }
}

/** The connection status, leading the More menu as on the board: a plain row with the status dot, opening connection settings. */
@Composable
private fun ConnectionMenuItem(state: SetupState?, click: () -> Unit) {
    val home = LocalHomePalette.current
    val status = dev.chirp.android.shell.notesConnectionStatus(state?.paired == true, state?.reachable, state?.tailscaleOff == true, SettingsStore(LocalContext.current).phoneFallback)
    val label = stringResource(status.label)
    val color = if (status.connected) LocalChirpRoles.current.lily else home.muted
    val description = stringResource(R.string.notes_library_connection, label)
    DropdownMenuItem({ Text(label, style = MaterialTheme.typography.titleSmall) }, click,
        leadingIcon = { Box(Modifier.size(10.dp).clip(androidx.compose.foundation.shape.CircleShape).background(color)) },
        modifier = Modifier.semantics { contentDescription = description })
}

@Composable
private fun SetupCard(progress: dev.chirp.android.shell.SetupProgress, fix: () -> Unit, dismiss: () -> Unit) {
    val home = LocalHomePalette.current
    Surface(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), shape = ChirpTokens.group, color = home.chrome,
        border = androidx.compose.foundation.BorderStroke(1.dp, home.rule)) {
        Row(Modifier.padding(start = 16.dp, top = 8.dp, bottom = 16.dp, end = 4.dp), verticalAlignment = Alignment.Top) {
            // At large text the glyph gives its column to the words, as on iOS.
            if (LocalDensity.current.fontScale < 1.5f) Icon(painterResource(R.drawable.ic_chirp_notification), null, Modifier.padding(top = 10.dp, end = 12.dp).size(28.dp), tint = MaterialTheme.colorScheme.primary)
            Column(Modifier.weight(1f).padding(top = 8.dp)) {
                Text(stringResource(R.string.notes_library_setup_title), style = MaterialTheme.typography.titleMedium)
                Text(stringResource(R.string.notes_library_setup_next, stringResource(progress.missing!!.next)), Modifier.padding(top = 4.dp), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                FilledTonalButton(fix, Modifier.padding(top = 12.dp), colors = ButtonDefaults.filledTonalButtonColors(containerColor = MaterialTheme.colorScheme.primaryContainer, contentColor = MaterialTheme.colorScheme.onPrimaryContainer)) {
                    Text(stringResource(progress.missing!!.action))
                }
            }
            IconButton(dismiss) { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.notes_library_setup_dismiss)) }
        }
    }
}

@Composable
internal fun LibraryEmpty(title: String, body: String, glyph: Boolean, modifier: Modifier = Modifier, actions: @Composable () -> Unit = {}) {
    val roles = LocalChirpRoles.current
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(112.dp), contentAlignment = Alignment.Center) {
            if (glyph) {
                listOf(112, 88, 64).forEach { size -> Box(Modifier.size(size.dp).border(1.dp, roles.koiDecor.copy(alpha = .22f), androidx.compose.foundation.shape.CircleShape)) }
                Icon(painterResource(R.drawable.ic_chirp_notification), null, Modifier.size(44.dp), tint = MaterialTheme.colorScheme.primary)
            } else Icon(painterResource(R.drawable.ic_search), null, Modifier.size(40.dp), tint = MaterialTheme.colorScheme.outline)
        }
        Text(title, Modifier.padding(top = 16.dp), style = MaterialTheme.typography.titleLarge.copy(fontFamily = androidx.compose.ui.text.font.FontFamily.Serif), textAlign = TextAlign.Center)
        Text(body, Modifier.widthIn(max = 290.dp).padding(top = 8.dp), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        actions()
        if (glyph && title == stringResource(R.string.notes_library_blank_title)) Row(Modifier.padding(top = 24.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(R.drawable.ic_lock), null, Modifier.padding(end = 6.dp).size(14.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(stringResource(R.string.notes_library_blank_footer), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

/**
 * The way back to the live note. One button for TalkBack — title, truthful recording/paused state and the frozen preview in
 * a single node, a named open action — while the running clock stays visible but quiet: no live region, so it never
 * re-announces every second.
 */
@Composable
private fun RecordingNoteCard(model: NotesModel, click: () -> Unit) {
    val home = LocalHomePalette.current
    // The preview freezes at the beginning of each capture, so live text never rearranges the library.
    val preview = remember(model.document.uid, model.state.active) { model.document.snippet }
    val paused = model.paused
    val state = captureState(model)
    Surface(Modifier.fillMaxWidth().combinedClickable(onClickLabel = stringResource(if (paused) R.string.notes_library_open_paused_recording else R.string.notes_library_open_the_recording), onClick = click)
        .semantics(mergeDescendants = true) { role = Role.Button; stateDescription = state },
        shape = ChirpTokens.group, color = home.chrome, border = androidx.compose.foundation.BorderStroke(1.dp, home.rule)) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (paused) Icon(painterResource(R.drawable.ic_pause), null, Modifier.size(28.dp), tint = home.muted)
                else if (model.recording) Ripple(model.level.toFloat(), Modifier.size(28.dp).clearAndSetSemantics { })
                else Ripple(0f, Modifier.size(28.dp).clearAndSetSemantics { }, animate = false)
                Text(model.displayTitle, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis, color = home.ink)
            }
            if (paused) Text(stringResource(R.string.notes_library_recording_state, state, model.elapsedText.text()), style = ChirpTokens.timer,
                color = home.muted)
            else Text(model.elapsedText.text(), style = ChirpTokens.timer, color = home.record)
            Text(preview.ifBlank { stringResource(if (paused) R.string.notes_library_preview_paused else R.string.notes_library_preview_recording) }, maxLines = 2, overflow = TextOverflow.Ellipsis,
                style = MaterialTheme.typography.bodyMedium, color = home.muted)
        }
    }
}

/**
 * A flat row over a subtle rule, as on the board: a semibold title, one muted ellipsized preview line when there is content,
 * a trailing localized clock time (tabular digits, moved under the title at accessibility sizes). The row paints its own
 * opaque Home surface so the swipe-delete layer stays hidden until a swipe actually pulls it into view, and that affordance
 * only speaks while it is being revealed — the row itself carries the named delete action. Routine facts (duration, open
 * to-dos, kept audio) ride in the row's accessibility text rather than on screen; only exceptional states show: the days
 * left in Recently Deleted, a recovered note, a retranscribe in flight. Swipe-to-delete, long-press selection and the
 * custom accessibility actions keep their wiring.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NoteLibraryRow(entry: NotesIndexEntry, query: String, snippet: String, selected: Boolean, selecting: Boolean, trash: Boolean, divider: Boolean,
                           click: () -> Unit, longClick: () -> Unit, delete: () -> Unit, restore: () -> Unit, now: Long) {
    val home = LocalHomePalette.current
    val scheme = MaterialTheme.colorScheme
    val swipe = rememberSwipeToDismissBoxState()
    val selectedState = stringResource(if (selected) R.string.notes_library_row_selected else R.string.notes_library_row_not_selected)
    val restoreLabel = stringResource(R.string.notes_library_restore)
    val deleteLabel = stringResource(R.string.notes_library_row_delete)
    val selectLabel = stringResource(R.string.notes_library_row_select)
    val large = LocalDensity.current.fontScale >= 1.5f
    val rowContext = LocalContext.current
    val time = remember(entry.updatedAt) { noteClock(rowContext, entry.updatedAt) }
    // The quiet facts the detail and accessibility carry, so the saved row stays title, preview and time.
    val quietFacts = buildList {
        if (!trash && entry.duration >= 1) add(notesDuration(entry.duration))
        if (!trash && entry.openTodos > 0) add(pluralStringResource(R.plurals.notes_library_open_tasks, entry.openTodos, entry.openTodos))
        if (!trash && entry.audioBytes > 0) add(stringResource(R.string.notes_library_kept_audio))
    }.joinToString(" · ")
    Column(Modifier.fillMaxWidth()) {
        SwipeToDismissBox(swipe, onDismiss = { delete() }, enableDismissFromStartToEnd = false, enableDismissFromEndToStart = !trash && !selecting,
            backgroundContent = {
                val deleteNote = stringResource(R.string.notes_library_delete_note)
                // The delete affordance speaks only while a swipe is actually pulling it into view.
                val revealing = swipe.targetValue != SwipeToDismissBoxValue.Settled
                Box(Modifier.fillMaxSize().background(scheme.errorContainer).padding(end = 20.dp), Alignment.CenterEnd) {
                    Icon(painterResource(R.drawable.ic_delete), if (revealing) deleteNote else null, tint = scheme.onErrorContainer)
                }
            }) {
            Row(Modifier.fillMaxWidth().background(home.surface).testTag("note-library-row").combinedClickable(onClick = click, onLongClick = longClick)
                .semantics(mergeDescendants = true) {
                    if (selecting) { role = Role.Checkbox; stateDescription = selectedState }
                    else if (quietFacts.isNotEmpty()) stateDescription = quietFacts
                    customActions = if (trash) listOf(CustomAccessibilityAction(restoreLabel) { restore(); true }) else listOf(CustomAccessibilityAction(deleteLabel) { delete(); true }, CustomAccessibilityAction(selectLabel) { longClick(); true })
                }.padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically) {
                if (selecting) { Checkbox(selected, null); Spacer(Modifier.width(12.dp)) }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    val age = if (trash) entry.deletedAt?.let { pluralStringResource(R.plurals.notes_library_days_left, notesDaysLeft(it, now), notesDaysLeft(it, now)) } else null
                    val title = @Composable { modifier: Modifier -> Text(highlightedNote(entry.title, query), modifier,
                        style = MaterialTheme.typography.titleMedium, color = home.ink, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                    // The clock sits at the end of the title line; at large text it moves under the title so the title is never squeezed.
                    if (trash || large) title(Modifier)
                    else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        title(Modifier.weight(1f))
                        Text(time, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), color = home.muted, maxLines = 1)
                    }
                    if (snippet.isNotBlank()) Text(highlightedNote(snippet, query), style = MaterialTheme.typography.bodyMedium, color = home.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (large && !trash) Text(time, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), color = home.muted, maxLines = 1)
                    // Only exceptional states show on the row: days left in Recently Deleted, a recovered note, a retranscribe in flight.
                    val retranscribing = !trash && RetranscribeGate.progress?.noteId == entry.id
                    if (trash && age != null || entry.recovered || retranscribing)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                            if (trash) age?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = home.muted) }
                            if (entry.recovered) Text(stringResource(R.string.notes_library_recovered), style = MaterialTheme.typography.bodySmall, color = LocalChirpRoles.current.moon)
                            if (retranscribing) CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                        }
                }
                if (trash && !selecting) FilledTonalButton(restore, Modifier.padding(start = 12.dp),
                    colors = ButtonDefaults.filledTonalButtonColors(containerColor = scheme.primaryContainer, contentColor = scheme.onPrimaryContainer)) { Text(restoreLabel) }
            }
        }
        if (divider) HorizontalDivider(Modifier.padding(start = 16.dp), thickness = 1.dp, color = home.rule)
    }
}
