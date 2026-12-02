package dev.chirp.android.ui

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasurePolicy
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.SubcomposeLayout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.*
import androidx.compose.ui.graphics.Color
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import dev.chirp.android.R

/** True inside a [SettingsGroup] card: rows and items are transparent there, the card carries the fill. */
internal val LocalInGroup = compositionLocalOf { false }

/**
 * A grouped list (spec §4.3): an eyebrow label, one `surface` card (radius 18) whose rows are separated by inset
 * hairlines, then an optional [caption] below the card. Hairlines sit between whatever the group emits, so a row that
 * emits nothing (hidden by a switch) leaves no empty gap.
 */
@Composable
internal fun SettingsGroup(title: String?, modifier: Modifier = Modifier, caption: String? = null, content: @Composable ColumnScope.() -> Unit) =
    Group(title, caption, modifier, content)

@Composable
internal fun SettingsGroup(modifier: Modifier = Modifier, caption: String? = null, content: @Composable ColumnScope.() -> Unit) = Group(null, caption, modifier, content)

@Composable
private fun Group(title: String?, caption: String?, modifier: Modifier, content: @Composable ColumnScope.() -> Unit) {
    Column(modifier.fillMaxWidth()) {
        // Uppercased in code (spec §3.1); the semantics keep the real title so TalkBack and tests read it as written.
        if (title != null) Text(title.uppercase(), Modifier.padding(start = 6.dp, end = 6.dp, bottom = 8.dp)
            .clearAndSetSemantics { text = AnnotatedString(title); heading() },
            style = ChirpTokens.eyebrow, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Surface(Modifier.fillMaxWidth(), shape = ChirpTokens.group, color = MaterialTheme.colorScheme.surface, contentColor = MaterialTheme.colorScheme.onSurface) {
            CompositionLocalProvider(LocalInGroup provides true) { DividedColumn(content) }
        }
        if (caption != null) Text(caption, Modifier.padding(start = 6.dp, end = 6.dp, top = 8.dp),
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** A column that draws a 1 dp hairline (inset 16 dp) between its non-empty children. */
@Composable
private fun DividedColumn(content: @Composable ColumnScope.() -> Unit) {
    val colour = MaterialTheme.colorScheme.outlineVariant
    val inset = with(LocalDensity.current) { 16.dp.toPx() }
    val thickness = with(LocalDensity.current) { 1.dp.toPx() }
    val lines = remember { mutableListOf<Int>() }
    val policy = remember { DividedPolicy(lines) }
    Layout({ DividedScope.content() }, Modifier.drawBehind {
        for (y in lines) drawRect(colour, Offset(inset, y.toFloat()), Size(size.width - inset, thickness))
    }, policy)
}

private object DividedScope : ColumnScope {
    override fun Modifier.weight(weight: Float, fill: Boolean) = this
    override fun Modifier.align(alignment: Alignment.Horizontal) = this
    override fun Modifier.alignBy(alignmentLine: androidx.compose.ui.layout.VerticalAlignmentLine) = this
    override fun Modifier.alignBy(alignmentLineBlock: (androidx.compose.ui.layout.Measured) -> Int) = this
}

private class DividedPolicy(private val lines: MutableList<Int>) : MeasurePolicy {
    override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
        val loose = constraints.copy(minHeight = 0)
        val placeables = measurables.map { it.measure(loose) }
        val width = if (constraints.hasBoundedWidth) constraints.maxWidth else placeables.maxOfOrNull { it.width } ?: 0
        lines.clear()
        var y = 0
        for (placeable in placeables) {
            if (placeable.height == 0) continue
            if (y > 0) lines.add(y)
            y += placeable.height
        }
        val height = y.coerceIn(constraints.minHeight, constraints.maxHeight)
        return layout(width.coerceAtLeast(constraints.minWidth), height) {
            var top = 0
            for (placeable in placeables) { placeable.placeRelative(0, top); top += placeable.height }
        }
    }
    override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) = measurables.maxOfOrNull { it.minIntrinsicWidth(height) } ?: 0
    override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<IntrinsicMeasurable>, height: Int) = measurables.maxOfOrNull { it.maxIntrinsicWidth(height) } ?: 0
    override fun IntrinsicMeasureScope.minIntrinsicHeight(measurables: List<IntrinsicMeasurable>, width: Int) = measurables.sumOf { it.minIntrinsicHeight(width) }
    override fun IntrinsicMeasureScope.maxIntrinsicHeight(measurables: List<IntrinsicMeasurable>, width: Int) = measurables.sumOf { it.maxIntrinsicHeight(width) }
}

/** Free-form content (chips, notes, buttons) in a [SettingsGroup]: transparent in the card, its own tile on the page. */
@Composable
internal fun SettingsItem(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val inGroup = LocalInGroup.current
    Column(modifier.fillMaxWidth().then(if (inGroup) Modifier else Modifier.clip(ChirpTokens.tile).background(MaterialTheme.colorScheme.surface))
        .padding(horizontal = 16.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp), content = content)
}

@Composable
private fun rowColors(destructive: Boolean = false) = ListItemDefaults.colors(
    containerColor = if (LocalInGroup.current) Color.Transparent else MaterialTheme.colorScheme.surface,
    headlineColor = if (destructive) LocalChirpRoles.current.record else MaterialTheme.colorScheme.onSurface,
    leadingIconColor = if (destructive) LocalChirpRoles.current.record else MaterialTheme.colorScheme.onSurfaceVariant,
    supportingColor = MaterialTheme.colorScheme.onSurfaceVariant,
)

/** `AlertDialog` fill: the card colour, so a dialog reads like the cards behind it. */
@Composable
internal fun dialogContainer(): Color = MaterialTheme.colorScheme.surface

/** The confirm button of a destructive dialog: `record` text, as a destructive row. */
@Composable
internal fun destructiveTextButtonColors() = ButtonDefaults.textButtonColors(contentColor = LocalChirpRoles.current.record)

/** The switch's colours (spec B9): green on, `track` off, with Material's outline kept on the off state so it stays 3:1. */
@Composable
internal fun chirpSwitchColors(): SwitchColors {
    val scheme = MaterialTheme.colorScheme
    return SwitchDefaults.colors(checkedTrackColor = LocalChirpRoles.current.lily, checkedThumbColor = Color.White, checkedBorderColor = Color.Transparent,
        uncheckedTrackColor = LocalChirpRoles.current.track, uncheckedThumbColor = scheme.onSurfaceVariant, uncheckedBorderColor = scheme.onSurfaceVariant)
}

@Composable
private fun SettingsRow(title: String, summary: String?, @DrawableRes icon: Int?, modifier: Modifier, destructive: Boolean = false,
                summaryMaxLines: Int = Int.MAX_VALUE, titleMaxLines: Int = Int.MAX_VALUE, trailing: (@Composable () -> Unit)? = null) {
    ListItem(headlineContent = { Text(title, maxLines = titleMaxLines, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis) }, modifier = modifier,
        supportingContent = summary?.let { { Text(it, maxLines = summaryMaxLines, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis) } },
        leadingContent = icon?.let { { Icon(painterResource(it), null) } },
        trailingContent = trailing, colors = rowColors(destructive))
}

private fun Modifier.row() = fillMaxWidth().heightIn(min = 56.dp)

/** A read-only row: title, summary and the ⓘ behind it (Settings → Connection → This device). */
@Composable
internal fun InfoRow(title: String, summary: String, infoTitle: String, infoBody: String, modifier: Modifier = Modifier) {
    SettingsRow(title, summary, null, modifier.row().semantics(mergeDescendants = true) { }) { InfoIcon(infoTitle, infoBody) }
}

/** ⓘ: the paragraph behind a row (spec §D Settings), so the row itself keeps to one line. */
@Composable
private fun InfoIcon(title: String, body: String) {
    var open by rememberSaveable { mutableStateOf(false) }
    val about = stringResource(R.string.settings_about_row, title)
    IconButton({ open = true }, Modifier.semantics { contentDescription = about }) {
        Icon(painterResource(R.drawable.ic_info), null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
    if (open) InfoSheet(title, body) { open = false }
}

/** The whole row toggles (one merged node: title, summary, switch, on/off); the [Switch] itself takes no input. */
@Composable
internal fun SwitchRow(title: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit, modifier: Modifier = Modifier,
                       summary: String? = null, @DrawableRes icon: Int? = null, enabled: Boolean = true,
                       infoTitle: String? = null, infoBody: String? = null) {
    SettingsRow(title, summary, icon, modifier.row().clip(MaterialTheme.shapes.extraSmall)
        .toggleable(checked, enabled = enabled, role = Role.Switch, onValueChange = onCheckedChange)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (infoTitle != null && infoBody != null) InfoIcon(infoTitle, infoBody)
            Switch(checked, onCheckedChange = null, enabled = enabled, colors = chirpSwitchColors())
        }
    }
}

/** Opens another screen, dialog or app: trailing chevron. */
internal val LocalNavSummaryLines = staticCompositionLocalOf { Int.MAX_VALUE }

@Composable
internal fun NavRow(title: String, onClick: () -> Unit, modifier: Modifier = Modifier, summary: String? = null,
                    @DrawableRes icon: Int? = null, enabled: Boolean = true, infoTitle: String? = null, infoBody: String? = null,
                    summaryMaxLines: Int = LocalNavSummaryLines.current) {
    SettingsRow(title, summary, icon, modifier.row().clip(MaterialTheme.shapes.extraSmall)
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick),
        summaryMaxLines = summaryMaxLines, titleMaxLines = if (summaryMaxLines == 1) 1 else Int.MAX_VALUE) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (infoTitle != null && infoBody != null) InfoIcon(infoTitle, infoBody)
            Icon(painterResource(R.drawable.ic_chevron_right), null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

/** Does something in place. [destructive] actions use the error colour. */
@Composable
internal fun ActionRow(title: String, onClick: () -> Unit, modifier: Modifier = Modifier, summary: String? = null,
                       @DrawableRes icon: Int? = null, destructive: Boolean = false, enabled: Boolean = true,
                       infoTitle: String? = null, infoBody: String? = null) {
    SettingsRow(title, summary, icon, modifier.row().clip(MaterialTheme.shapes.extraSmall)
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick), destructive) {
        if (infoTitle != null && infoBody != null) InfoIcon(infoTitle, infoBody)
    }
}

/**
 * Single-select choice (Stop dictation, Keep for, App colours). When every option fits on one line it is a segmented
 * control: an `inkWash` capsule track and a `segThumb` thumb that springs between options, the chosen label in ink
 * and semibold. When they don't (long or localised labels, large fonts) it falls back to wrapping chips, the chosen
 * one inverted (ink fill, on-tint text, a check). Same semantics either way: one selectable group, one selected option.
 */
@Composable
internal fun <T> ChoiceChips(options: List<T>, selected: T, label: (T) -> String, modifier: Modifier = Modifier, onSelect: (T) -> Unit) {
    val labels = options.map(label)
    val segmentStyle = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold)
    SubcomposeLayout(modifier.fillMaxWidth().selectableGroup()) { constraints ->
        // Probe: each label on one line, never placed and carrying no semantics; the widest sets every segment's width.
        val widest = subcompose("probe") {
            labels.forEach { Text(it, Modifier.padding(horizontal = 16.dp).clearAndSetSemantics { }, style = segmentStyle, maxLines = 1, softWrap = false) }
        }.maxOfOrNull { it.measure(Constraints()).width } ?: 0
        val fits = labels.isNotEmpty() && (!constraints.hasBoundedWidth || widest * labels.size <= constraints.maxWidth - 4.dp.roundToPx())
        val placeable = subcompose(if (fits) "segmented" else "chips") {
            if (fits) SegmentedChoice(options, selected, labels, segmentStyle, onSelect) else ChipChoice(options, selected, labels, onSelect)
        }.map { it.measure(constraints.copy(minHeight = 0)) }
        val width = placeable.maxOfOrNull { it.width } ?: 0
        val height = placeable.sumOf { it.height }
        layout(width.coerceAtLeast(constraints.minWidth), height) { var y = 0; placeable.forEach { it.placeRelative(0, y); y += it.height } }
    }
}

@Composable
private fun <T> SegmentedChoice(options: List<T>, selected: T, labels: List<String>, style: androidx.compose.ui.text.TextStyle, onSelect: (T) -> Unit) {
    val roles = LocalChirpRoles.current
    val scheme = MaterialTheme.colorScheme
    val index = options.indexOf(selected).coerceAtLeast(0)
    val animate = animatorScale() > 0f
    val position by animateFloatAsState(index.toFloat(), if (animate) spring(dampingRatio = 0.7f, stiffness = Spring.StiffnessMediumLow) else snap(), label = "segment")
    BoxWithConstraints(Modifier.fillMaxWidth().testTag("choice-segmented").clip(CircleShape).background(scheme.secondaryContainer).padding(2.dp)) {
        val segment = maxWidth / options.size
        Box(Modifier.offset { androidx.compose.ui.unit.IntOffset((segment * position).roundToPx(), 0) }.width(segment).height(40.dp).background(roles.segThumb, CircleShape))
        Row(Modifier.fillMaxWidth()) {
            options.forEachIndexed { i, option ->
                val chosen = i == index
                Box(Modifier.weight(1f).height(40.dp).clip(CircleShape).selectable(chosen, role = Role.RadioButton) { onSelect(option) },
                    contentAlignment = Alignment.Center) {
                    Text(labels[i], style = style.copy(fontWeight = if (chosen) FontWeight.SemiBold else FontWeight.Medium),
                        color = if (chosen) scheme.onSurface else scheme.onSurfaceVariant, maxLines = 1)
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun <T> ChipChoice(options: List<T>, selected: T, labels: List<String>, onSelect: (T) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    FlowRow(Modifier.fillMaxWidth().testTag("choice-chips"), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        options.forEachIndexed { i, option ->
            val chosen = option == selected
            FilterChip(chosen, { onSelect(option) }, label = { Text(labels[i], style = MaterialTheme.typography.labelMedium.copy(fontWeight = if (chosen) FontWeight.SemiBold else FontWeight.Medium)) },
                shape = CircleShape,
                leadingIcon = if (chosen) { { Icon(painterResource(R.drawable.ic_check), null, Modifier.size(FilterChipDefaults.IconSize)) } } else null,
                colors = FilterChipDefaults.filterChipColors(containerColor = scheme.secondaryContainer, labelColor = LocalChirpRoles.current.body,
                    selectedContainerColor = scheme.primary, selectedLabelColor = scheme.onPrimary, selectedLeadingIconColor = scheme.onPrimary),
                border = FilterChipDefaults.filterChipBorder(true, chosen, borderColor = Color.Transparent, selectedBorderColor = Color.Transparent))
        }
    }
}

/** Which look a [ChirpButton] has: one filled ink button per card, the rest quiet. */
internal enum class ButtonKind { Primary, Secondary, Danger, Ghost }

/**
 * The pill button (spec B4). Primary is ink on on-tint, secondary an `inkWash` fill with ink text, danger the same fill
 * with `record` text, ghost bare ink text. 50 dp tall (38 small), capsule, with a 0.97 press scale.
 */
@Composable
internal fun ChirpButton(onClick: () -> Unit, modifier: Modifier = Modifier, kind: ButtonKind = ButtonKind.Secondary, small: Boolean = false,
                         enabled: Boolean = true, content: @Composable RowScope.() -> Unit) {
    val scheme = MaterialTheme.colorScheme
    val roles = LocalChirpRoles.current
    val interaction = remember { MutableInteractionSource() }
    val pressed by interaction.collectIsPressedAsState()
    val scale by animateFloatAsState(if (pressed && animatorScale() > 0f) 0.97f else 1f, spring(dampingRatio = 0.7f, stiffness = Spring.StiffnessMediumLow), label = "press")
    val colors = when (kind) {
        ButtonKind.Primary -> ButtonDefaults.buttonColors(containerColor = scheme.primary, contentColor = scheme.onPrimary)
        ButtonKind.Secondary -> ButtonDefaults.buttonColors(containerColor = scheme.secondaryContainer, contentColor = scheme.onSecondaryContainer)
        ButtonKind.Danger -> ButtonDefaults.buttonColors(containerColor = scheme.secondaryContainer, contentColor = roles.record)
        ButtonKind.Ghost -> ButtonDefaults.buttonColors(containerColor = Color.Transparent, contentColor = scheme.primary)
    }
    Button(onClick, modifier.heightIn(min = if (small) 38.dp else 50.dp).graphicsLayer { scaleX = scale; scaleY = scale }, enabled = enabled, shape = CircleShape,
        colors = colors, contentPadding = PaddingValues(horizontal = if (small) 16.dp else 24.dp, vertical = 0.dp), interactionSource = interaction,
        content = { ProvideTextStyle(if (small) MaterialTheme.typography.labelLarge.copy(fontSize = 14.sp) else MaterialTheme.typography.labelLarge) { content() } })
}

internal enum class StatusKind(@DrawableRes val icon: Int) { Info(R.drawable.ic_info), Success(R.drawable.ic_check_circle), Warning(R.drawable.ic_warning), Error(R.drawable.ic_error) }

/**
 * The banner's fill and text colour. Info and success are a plain card on the page, or the `tile` fill when the banner
 * sits inside a card ([inCard]); never the tint-wash. The lily check carries success. Warning and error are their containers.
 */
internal fun statusColors(scheme: ColorScheme, kind: StatusKind, inCard: Boolean = false): Pair<Color, Color> = when (kind) {
    StatusKind.Info -> (if (inCard) scheme.surfaceContainerHigh else scheme.surface) to scheme.onSurface
    StatusKind.Success -> (if (inCard) scheme.surfaceContainerHigh else scheme.surface) to scheme.onSurface
    StatusKind.Warning -> scheme.tertiaryContainer to scheme.onTertiaryContainer
    StatusKind.Error -> scheme.errorContainer to scheme.onErrorContainer
}

/** Status card. [live] announces changes politely, as the setup status line always has. */
@Composable
internal fun StatusBanner(kind: StatusKind, title: String, modifier: Modifier = Modifier, body: String? = null,
                          action: String? = null, onAction: () -> Unit = {}, live: Boolean = false) {
    val inCard = LocalInGroup.current
    val (container, content) = statusColors(MaterialTheme.colorScheme, kind, inCard)
    Surface(modifier.fillMaxWidth(), shape = if (inCard) ChirpTokens.tile else ChirpTokens.group, color = container, contentColor = content) {
        Row(Modifier.padding(16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(painterResource(kind.icon), null, tint = if (kind == StatusKind.Success) LocalChirpRoles.current.lily else LocalContentColor.current)
            Column(Modifier.weight(1f).semantics(mergeDescendants = true) { if (live) liveRegion = LiveRegionMode.Polite },
                verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(title, style = if (body == null) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.titleSmall)
                body?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
            }
            if (action != null) ChirpButton(onAction, Modifier.align(Alignment.CenterVertically), kind = ButtonKind.Ghost, small = true) { Text(action) }
        }
    }
}

/** Long explanations live here so screens can show one line plus "Learn more". */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InfoSheet(title: String, body: String, onDismiss: () -> Unit) {
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = MaterialTheme.colorScheme.surface) {
        InfoSheetContent(title, body, onDismiss)
    }
}

@Composable
internal fun InfoSheetContent(title: String, body: String, onDismiss: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(start = 24.dp, end = 24.dp, bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge)
        Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        ChirpButton(onDismiss, Modifier.align(Alignment.End), kind = ButtonKind.Ghost) { Text(stringResource(R.string.settings_close)) }
    }
}

/** "Learn more" link that opens an [InfoSheet]. */
@Composable
internal fun LearnMore(title: String, body: String, modifier: Modifier = Modifier, label: String = stringResource(R.string.settings_learn_more)) {
    var open by rememberSaveable { mutableStateOf(false) }
    ChirpButton({ open = true }, modifier, kind = ButtonKind.Ghost, small = true) { Text(label) }
    if (open) InfoSheet(title, body) { open = false }
}
