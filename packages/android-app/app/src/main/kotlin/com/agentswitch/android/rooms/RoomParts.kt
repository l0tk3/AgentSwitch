package com.agentswitch.android.rooms

import com.agentswitch.android.design.plain
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.style.TextOverflow
import com.agentswitch.android.components.LocalOpenLink
import com.agentswitch.kit.api.RoomRefs
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.CompositionLocalProvider
import com.agentswitch.android.components.CodeBlock
import com.agentswitch.android.components.TableView
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.RoomTables
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.android.components.inlineAnnotated
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.ClassicWaitingDot
import com.agentswitch.android.design.Fonts
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.SantaHatOverlay
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.WaitingSquare
import com.agentswitch.android.design.colorOf
import com.agentswitch.kit.api.RoomFace
import com.agentswitch.kit.api.RoomMarkdown
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomYou
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomText
import com.agentswitch.kit.api.SeatState
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.feed.ModelName
import com.agentswitch.kit.live.ShadedSprite
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.roundToInt
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.style.TextDecoration
import com.agentswitch.kit.api.RoomRun
import com.agentswitch.kit.feed.InlineRun
import com.agentswitch.kit.feed.InlineText

// The pieces a room is drawn with (docs/chatroom-v0.md §1 头像, §6.1, §10): a seat's face, its state's mark and word,
// a message's text with its `@names`, and the pictures Chat Room adds. The iPhone's `RoomParts.swift`.

/**
 * A seat's face: its 5 × 5 pattern in its colour — square cells in the pixel look, round dots in the classic one. The
 * user is a fixed `YOU`. `side`: the side of the box; the cells are a fifth of what is left inside it.
 */
@Composable
fun RoomFaceView(face: RoomFace?, modifier: Modifier = Modifier, you: Boolean = false, side: Dp = 26.dp) {
    val classic = LocalLook.current.isClassic
    if (you) {
        Box(
            modifier.size(side).background(if (classic) Theme.signal else Theme.ink, if (classic) RoundedCornerShape(side * 0.3f) else RectangleShape)
                .semantics { contentDescription = RoomWords.you },
            contentAlignment = Alignment.Center,
        ) {
            // Its own line height: the default one (24sp) is taller than a small face and pushed the word down.
            Text("YOU", color = if (classic) Theme.onFill else Theme.base, fontSize = (side.value * 0.38f).sp, fontWeight = FontWeight.Bold,
                fontFamily = if (classic) FontFamily.Default else Fonts.mono, maxLines = 1, lineHeight = (side.value * 0.46f).sp)
        }
        return
    }
    val shown = face ?: RoomFace.fallback
    val color = colorOf(shown.rgb(Theme.isDark))
    val cells = shown.cells
    Canvas(
        modifier.size(side)
            .then(if (classic) Modifier.background(color.copy(alpha = 0.2f), RoundedCornerShape(side * 0.3f)) else Modifier.border(1.dp, color.copy(alpha = 0.45f), RectangleShape))
            .clearAndSetSemantics { },
    ) {
        // Whole pixels per cell; the classic look's dots stand a gap apart.
        val unit = max(1f, 1.dp.toPx().roundToInt().toFloat())
        val gap = if (classic) unit else 0f
        val cell = max(unit, floor((size.width - 4.dp.toPx()) / 5 / unit) * unit - gap)
        val step = cell + gap
        val drawn = step * 5 - gap
        val origin = Offset(((size.width - drawn) / 2).roundToInt().toFloat(), ((size.height - drawn) / 2).roundToInt().toFloat())
        for ((x, y) in cells) {
            val at = Offset(origin.x + x * step, origin.y + y * step)
            if (classic) drawRoundRect(color, at, Size(cell, cell), CornerRadius(cell * 0.35f)) else drawRect(color, at, Size(cell, cell))
        }
    }
}

/**
 * A member's avatar in the look in force (2026-11-24): the pixel look shows its pixel avatar — a 5 × 5 face drawn as a
 * seat's face, or a 16 × 16 character — and the classic look its classic one, an emoji on a round ground of a face
 * colour. Unchosen: the seat's face; its initials on the face's colour. The user is a fixed `YOU`.
 */
@Composable
fun RoomAvatarView(
    seat: RoomSeat?,
    modifier: Modifier = Modifier,
    you: Boolean = false,
    side: Dp = 26.dp,
    handle: String = seat?.handle ?: "",
    santaHat: Boolean = true,
) {
    val rewound = seat?.rewound?.marked == true
    val showHat = santaHat && Theme.hasHolidayDecor && side >= 18.dp
    // Taken back on Claude's safeguard or by a recall (user #288; on the phone #888): an amber `↺` until seen on its card.
    if (!rewound && !showHat) { AvatarDrawn(seat, modifier, you, side, handle); return }
    val classic = LocalLook.current.isClassic
    Box(modifier.graphicsLayer { clip = false }) {
        AvatarDrawn(seat, Modifier, you, side, handle)
        if (showHat) {
            SantaHatOverlay(side = side, classic = classic, modifier = Modifier.align(Alignment.TopStart))
        }
        if (rewound) {
            val mark = maxOf(side * 0.44f, 11.dp)
            Box(
                Modifier.align(Alignment.TopEnd).offset(x = side * 0.16f, y = -side * 0.16f).size(mark)
                    .background(Theme.waiting, if (classic) androidx.compose.foundation.shape.CircleShape else RectangleShape),
                contentAlignment = Alignment.Center,
            ) {
                if (classic) Text("↺", color = Color.White, style = plain(maxOf((side.value * 0.32f).toInt(), 8), FontWeight.Bold))
                else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.rewind, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Color.Black)
            }
        }
    }
}

@Composable
private fun AvatarDrawn(seat: RoomSeat?, modifier: Modifier, you: Boolean, side: Dp, handle: String) {
    // The user's own: `YOU`, until they choose one for this look (the Mac's, user #495).
    val classicLook = LocalLook.current.isClassic
    if ((you || seat?.isUser == true) && (if (classicLook) seat?.avatar?.classic == null else seat?.avatar?.pixel == null)) { RoomFaceView(null, modifier, you = true, side = side); return }
    if (classicLook) {
        val chosen = seat?.avatar?.classic?.takeIf { it.emoji.isNotEmpty() }
        ClassicAvatarView(chosen?.emoji, chosen?.bg ?: (seat?.face ?: RoomFace(color = RoomAvatarArt.faceColor(handle))).color, handle, modifier, side)
    } else {
        val pixel = seat?.avatar?.pixel
        if (pixel?.isGrid == true) PixelGridView(pixel, modifier, side)
        else RoomFaceView(pixel?.face ?: seat?.face, modifier, side = side)
    }
}

/** The classic look's avatar: `emoji` (or, without one, the handle's initials) on a circle of face colour `bg`. */
@Composable
fun ClassicAvatarView(emoji: String?, bg: Int, handle: String, modifier: Modifier = Modifier, side: Dp = 26.dp) {
    val ground = colorOf(RoomFace(color = bg).rgb(Theme.isDark))
    Box(
        // None chosen (the Mac's B, user #494): its initials in its colour on a light wash of the same — a solid disc
        // under white letters was heavy with several in a row.
        modifier.size(side).background(ground.copy(alpha = if (emoji != null) 0.35f else 0.2f), androidx.compose.foundation.shape.CircleShape)
            .semantics { contentDescription = "@$handle" },
        contentAlignment = Alignment.Center,
    ) {
        if (emoji != null) Text(emoji, fontSize = (side.value * 0.58f).sp, maxLines = 1, lineHeight = (side.value * 0.7f).sp)
        else Text(com.agentswitch.kit.api.RoomAvatar.initials(handle), color = ground, fontSize = (side.value * 0.4f).sp, fontWeight = FontWeight.Bold, maxLines = 1,
            lineHeight = (side.value * 0.48f).sp)
    }
}

/** A 16 × 16 pixel character, whole pixels per cell, centred in its box; `.` cells left empty. */
@Composable
fun PixelGridView(avatar: com.agentswitch.kit.api.PixelAvatar, modifier: Modifier = Modifier, side: Dp = 26.dp) {
    val pixels = androidx.compose.runtime.remember(avatar) { avatar.pixels.map { (x, y, rgb) -> Triple(x, y, colorOf(rgb)) } }
    val n = avatar.side.coerceAtLeast(1)
    Canvas(modifier.size(side).border(1.dp, Theme.line, RectangleShape).clearAndSetSemantics { }) {
        val cell = max(1f, floor(size.width / n))
        val drawn = cell * n
        val origin = Offset(((size.width - drawn) / 2).roundToInt().toFloat(), ((size.height - drawn) / 2).roundToInt().toFloat())
        for ((x, y, color) in pixels) drawRect(color, Offset(origin.x + x * cell, origin.y + y * cell), Size(cell, cell))
    }
}

/** A face colour for a handle with no seat to say it (the service's `faceColor`). */
object RoomAvatarArt {
    fun faceColor(name: String): Int {
        var h = 0L
        for (ch in name) h = ((h * 31) + ch.code) and 0xFFFFFFFFL
        return (((h xor (h ushr 7)) and 0xFFFFFFFFL) % 10).toInt()
    }
}

/**
 * A seat's state as a mark (§6.1). Amber is what needs the user's hands, red what went wrong; what mends itself has no
 * colour — a spinner while it tries again, a dim key while it only waits. Never the colour alone: the word stands
 * beside it.
 */
@Composable
fun SeatStateMark(state: SeatState?, modifier: Modifier = Modifier, mark: SeatState.Mark? = state?.mark) {
    val classic = LocalLook.current.isClassic
    Box(modifier, contentAlignment = Alignment.Center) {
        when (mark) {
            SeatState.Mark.Spinner -> BrailleSpinner(color = if (state == SeatState.Reconnecting) Theme.secondaryInk else Theme.busy)
            SeatState.Mark.Amber -> if (classic) ClassicWaitingDot() else WaitingSquare()
            SeatState.Mark.Ready -> PixelSprite(PixelArt.square, pixel = 2.dp, color = Theme.done)
            SeatState.Mark.Red -> PixelSprite(PixelArt.square, pixel = 2.dp, color = Theme.failed)
            SeatState.Mark.Held -> PixelSprite(if (classic) PixelArt.square else RoomArt.dither, Modifier.alpha(if (classic) 0.45f else 1f), pixel = 2.dp, color = Theme.secondaryInk)
            SeatState.Mark.Ended, null -> PixelSprite(PixelArt.hollow, pixel = 2.dp, color = Theme.inkDim)
        }
    }
}

/** The colour a state's word is written in beside the mark: only what needs the user or went wrong has one. */
@Composable
fun SeatState?.wordColor(): Color = when (this?.mark) {
    SeatState.Mark.Amber -> Theme.waiting
    SeatState.Mark.Red -> Theme.failed
    else -> Theme.secondaryInk
}

/** State word colour for a room seat: neutral when busy/waiting in another room (#6229). */
@Composable
fun RoomSeat.wordColor(): Color = if (busyElsewhere) Theme.secondaryInk else state.wordColor()

/**
 * Chat Room's own 1-bit pictures (the concept page's): people, a reply's arrow, the Files folder of the Terminals
 * page's top bar, and the dithered key of a seat that only waits.
 */
object RoomArt {
    val people = listOf("..##...##", "..##...##", ".####.###", ".####.###")
    val reply = listOf("..#....", ".##....", "#######", ".##...#", "..#...#")
    val files = listOf("####.....", "#...#####", "#.......#", "#.......#", "#.......#", "#.......#", "#########")
    /** A push pin: head, collar, needle (a pinned channel, beside its name). */
    val pin = listOf(".###.", ".###.", ".###.", "#####", "..#..", "..#..", "..#..")
    val dither = listOf("#.#.", ".#.#", "#.#.", ".#.#")

    fun agentName(harness: String): String = ModelName.harness(harness)
}

/**
 * The Rooms tab's picture in the pixel look (the app's own): a speech box raised off the ground — a light edge above
 * and left, a dark one below and right — two lines written in it, its tail below.
 */
val ShadedSprite.Companion.rooms: ShadedSprite
    get() = roomsSprite

private val roomsSprite = ShadedSprite(listOf(
    "WWWWWWWWWWWWWWW#", "W##############m", "W##############m", "W##kkkkkkkkk###m", "W##############m", "W##kkkkkk######m",
    "W##############m", "W##############m", "#mmmW##mmmmmmmmd", "....W#m.........", "....W#d.........", "....#d..........",
))

/** An agent's mark at a line's size, dim: beside a name, in a member's row. */
@Composable
fun RoomAgentMark(agent: String, modifier: Modifier = Modifier, pixel: Dp = 2.dp) {
    val canonical = if (agent == "antigravity") "agy" else agent
    Box(modifier.semantics { contentDescription = RoomArt.agentName(canonical) }) {
        PixelSprite(PixelArt.agents[canonical] ?: PixelArt.square, pixel = pixel, color = Theme.secondaryInk, strength = 0.9f, shadow = false)
    }
}

object RoomWords {
    private fun at(ms: Long) = Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault())

    /** A message's time in its head: the hour and minute. */
    fun time(ms: Long): String = at(ms).let { "%02d:%02d".format(it.hour, it.minute) }

    /** When, in a list's line: today's hour and minute, else its day. */
    fun stamp(ms: Long): String = if (at(ms).toLocalDate() == LocalDate.now()) time(ms) else day(ms)

    /** The day written above the first message of a day. */
    fun day(ms: Long): String {
        val day = at(ms).toLocalDate()
        val today = LocalDate.now()
        return when (day) {
            today -> "Today"
            today.minusDays(1) -> "Yesterday"
            else -> "${day.monthValue}/${day.dayOfMonth}"
        }
    }

    /** The name the user goes by in every room (user #591), kept from the last room read; null: "You". Held here as
     *  state, so what shows it is drawn again when it changes (and in the kit's [RoomYou], for the list's lines). */
    var youName: String? by mutableStateOf(RoomYou.name)
        private set

    /** The room just read says what the user is called now. */
    fun knowYou(detail: RoomDetail?) {
        knowYou(detail?.seat(RoomSeat.you) ?: return)
    }

    /** The user's seat as a room or the followed topics give it (user #2355) says what they are called now. */
    fun knowYou(seat: RoomSeat) {
        RoomYou.name = seat.name
        if (youName != seat.name) youName = seat.name
    }

    /** Another Mac (or none): what the last one called the user is not this one's, until it says. */
    fun forgetYou() {
        RoomYou.name = null
        youName = null
    }

    /** What is shown where "You" was: the user's name, or "You". */
    val you: String get() = youName?.takeIf { it.isNotBlank() } ?: "You"

    fun who(handle: String): String = if (handle == RoomSeat.you) you else handle

    /** A file of a message as it is named: its last part. */
    fun fileName(path: String): String = path.trimEnd('/').substringAfterLast('/').ifEmpty { path }

    /**
     * A message's text as it is drawn: `@names` of seats firm (the classic look: in the accent), the user's own on a
     * ground, `code` in the code font; the plain words' Markdown as it reads (RoomMarkdown), a link tapped to `onLink`.
     */
    /** In a link's label (review #2576, #2578): tapped, it opens the link, as the words round it do. */
    private fun AnnotatedString.Builder.linked(url: String?, onLink: (String) -> Unit, color: Color, body: AnnotatedString.Builder.() -> Unit) {
        if (url == null) return body()
        val link = LinkAnnotation.Url(url, TextLinkStyles(SpanStyle(color = color, textDecoration = TextDecoration.Underline))) { onLink(url) }
        withLink(link) { body() }
    }

    /**
     * Inline Markdown for list & topic previews (`RoomListRow`, `MentionRow`, `RoomTopicLists`, `RoomTopics`, `QuoteBar`;
     * #5186, #5333, #6460): strips fenced code delimiters line-by-line before flattening newlines, renders bold, italic,
     * strikethrough, mentions, and inline code while stripping clickable `LinkAnnotation` spans so taps always open the
     * row or card.
     */
    fun preview(
        text: String,
        classic: Boolean,
        ink: Color,
        base: Color,
        signal: Color,
        code: Color,
        handles: Set<String> = emptySet(),
    ): AnnotatedString {
        val flat = RoomText.singleLine(text)
        return buildAnnotatedString {
            val words = ArrayList<InlineRun>()
            fun flush() {
                if (words.isEmpty()) return
                append(inlineAnnotated(InlineText.of(words), {}, signal, code, linkable = false))
                words.clear()
            }
            for (run in RoomMarkdown.message(flat, handles)) {
                when (run) {
                    is RoomRun.Words -> words += run.run
                    is RoomRun.Code -> {
                        flush()
                        val style = SpanStyle(
                            fontFamily = Fonts.mono, fontSize = 12.sp, background = code,
                            fontWeight = if (run.bold) FontWeight.Bold else null,
                            fontStyle = if (run.italic) FontStyle.Italic else null,
                            textDecoration = if (run.strikethrough) TextDecoration.LineThrough else null,
                        )
                        withStyle(style) { append(run.text) }
                    }
                    is RoomRun.Mention -> {
                        flush()
                        val me = run.name == RoomSeat.you
                        val onSig = if (signal.red * 0.2126f + signal.green * 0.7152f + signal.blue * 0.0722f > 0.45f) Color(0xFF0B0F1A) else Color.White
                        val style = if (classic) {
                            SpanStyle(fontWeight = if (run.bold) FontWeight.Bold else FontWeight.Medium, color = if (me) onSig else signal, background = if (me) signal else Color.Unspecified)
                        } else {
                            SpanStyle(fontFamily = Fonts.mono, fontSize = 12.sp, fontWeight = if (run.bold) FontWeight.Bold else FontWeight.SemiBold, color = if (me) base else ink, background = if (me) ink else Color.Unspecified)
                        }
                        val looks = style.copy(fontStyle = if (run.italic) FontStyle.Italic else null, textDecoration = if (run.strikethrough) TextDecoration.LineThrough else null)
                        withStyle(looks) { append(if (me) " @${run.name} " else "@${run.name}") }
                    }
                }
            }
            flush()
        }
    }

    fun text(text: String, handles: Set<String>, classic: Boolean, ink: Color, base: Color, signal: Color, code: Color, onLink: (String) -> Unit = {}, known: RoomRefs.Known? = null): AnnotatedString = buildAnnotatedString {
        val words = ArrayList<InlineRun>()
        fun flush() {
            if (words.isEmpty()) return
            append(inlineAnnotated(InlineText.of(words), onLink, signal, code))
            words.clear()
        }
        // Read whole (lead #2553): a `**` before a `code` or an @name closes after it.
        val drawn = RoomMarkdown.message(text, handles)
        for (run in if (known == null) drawn else RoomRefs.linked(drawn, text, known)) {
            when (run) {
                is RoomRun.Words -> words += run.run
                is RoomRun.Code -> {
                    flush()
                    val style = SpanStyle(
                        fontFamily = Fonts.mono, fontSize = 14.sp, background = code,
                        fontWeight = if (run.bold) FontWeight.Bold else null,
                        fontStyle = if (run.italic) FontStyle.Italic else null,
                        textDecoration = if (run.strikethrough) TextDecoration.LineThrough else null,
                    )
                    linked(run.link, onLink, signal) { withStyle(style) { append(run.text) } }
                }
                is RoomRun.Mention -> {
                    flush()
                    val me = run.name == RoomSeat.you
                    val onSig = if (signal.red * 0.2126f + signal.green * 0.7152f + signal.blue * 0.0722f > 0.45f) Color(0xFF0B0F1A) else Color.White
                    val style = if (classic) {
                        SpanStyle(fontWeight = if (run.bold) FontWeight.Bold else FontWeight.Medium, color = if (me) onSig else signal, background = if (me) signal else Color.Unspecified)
                    } else {
                        SpanStyle(fontFamily = Fonts.mono, fontSize = 14.sp, fontWeight = if (run.bold) FontWeight.Bold else FontWeight.SemiBold, color = if (me) base else ink, background = if (me) ink else Color.Unspecified)
                    }
                    val looks = style.copy(fontStyle = if (run.italic) FontStyle.Italic else null, textDecoration = if (run.strikethrough) TextDecoration.LineThrough else null)
                    linked(run.link, onLink, signal) { withStyle(looks) { append(if (me) " @${run.name} " else "@${run.name}") } }
                }
            }
        }
        flush()
    }
}

/** The numbers of the room whose words are drawn, `#1572` in them a link (RoomRefs); null: none is. */
val LocalRoomRefs = compositionLocalOf<RoomRefs.Known?> { null }

/** [content] with the `#1572` in what is said links, taken here: `go` to the message; any other link as before. */
@Composable
fun RoomRefTaps(known: RoomRefs.Known?, go: (Int) -> Unit, content: @Composable () -> Unit) {
    val outer = LocalOpenLink.current
    CompositionLocalProvider(LocalRoomRefs provides known, LocalOpenLink provides { url -> RoomRefs.seq(url)?.let(go) ?: outer(url) }, content = content)
}

/**
 * What a message says (user #191 tables, #6411 fenced code blocks): its stretches of text as `RoomWords.text` draws
 * them, its tables (`TableView`), and its fenced code blocks (`CodeBlock`: monospace, horizontal scroll, language tag
 * & Copy, no `@mention`/`#ref` parsing inside). With no table or code block it is the one text it always was.
 * `folded`: a long message's first 12 lines — a text's lines, or that height clipped when it holds tables/code blocks.
 */
@Composable
fun RoomMessageText(text: String, handles: Set<String>, classic: Boolean, folded: Boolean) {
    val segments = androidx.compose.runtime.remember(text) { RoomTables.segments(text) }
    val onLink = LocalOpenLink.current
    val known = LocalRoomRefs.current
    val style = plain(15).copy(lineHeight = 21.sp)
    val only = segments.singleOrNull() as? RoomTables.Segment.Text
    if (only != null) {
        Text(
            RoomWords.text(only.text, handles, classic, Theme.ink, Theme.base, Theme.signal, Theme.code, onLink, known),
            color = Theme.ink, style = style,
            maxLines = if (folded) RoomText.foldLines else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis,
        )
        return
    }
    val fold = with(LocalDensity.current) { (21.sp * RoomText.foldLines).toDp() }
    Column(
        (if (folded) Modifier.heightIn(max = fold).clipToBounds() else Modifier),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        for (segment in segments) when (segment) {
            is RoomTables.Segment.Text -> Text(
                RoomWords.text(segment.text, handles, classic, Theme.ink, Theme.base, Theme.signal, Theme.code, onLink, known),
                color = Theme.ink, style = style,
            )
            is RoomTables.Segment.Table -> TableView(segment.table, size = 15)
            is RoomTables.Segment.Code -> CodeBlock(segment.text, language = segment.language)
        }
    }
}
