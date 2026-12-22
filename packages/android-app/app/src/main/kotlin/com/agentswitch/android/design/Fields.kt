package com.agentswitch.android.design

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldDecorator
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle

/**
 * A line of text to type into, with no frame of its own (the row or box around it is the frame): the ink, the
 * signal colour for the caret, `placeholder` while it is empty.
 */
@Composable
fun PlainField(
    value: String,
    onValueChange: (String) -> Unit,
    modifier: Modifier = Modifier,
    placeholder: String = "",
    style: TextStyle = plain(16),
    singleLine: Boolean = true,
    enabled: Boolean = true,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    keyboardActions: KeyboardActions = KeyboardActions.Default,
) {
    BasicTextField(
        value = value,
        onValueChange = onValueChange,
        modifier = modifier,
        enabled = enabled,
        singleLine = singleLine,
        textStyle = style.copy(color = Theme.ink),
        cursorBrush = SolidColor(Theme.signal),
        keyboardOptions = keyboardOptions,
        keyboardActions = keyboardActions,
        decorationBox = { inner ->
            Box {
                if (value.isEmpty() && placeholder.isNotEmpty()) Text(placeholder, color = Theme.inkDim, style = style, maxLines = 1)
                inner()
            }
        },
    )
}

/**
 * [PlainField] over a [TextFieldState]: the field the text, the caret and what the keyboard is composing live in, held by
 * whoever owns what is written (a room's box, a topic's, a terminal's reply). Only this kind of field tells the keyboard
 * which kinds of content it takes, so a picture the keyboard offers (Gboard's clipboard, a long press's Paste) reaches a
 * `Modifier.contentReceiver` on it; the value-based field says it takes text only and the keyboard does not offer one
 * (lead #3144).
 */
@Composable
fun PlainField(
    state: TextFieldState,
    modifier: Modifier = Modifier,
    placeholder: String = "",
    style: TextStyle = plain(16),
    singleLine: Boolean = true,
    enabled: Boolean = true,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    /** The keyboard's own key (Done, Go); null: what it does by itself. */
    onKeyboardAction: androidx.compose.foundation.text.input.KeyboardActionHandler? = null,
) {
    BasicTextField(
        state = state,
        modifier = modifier,
        enabled = enabled,
        textStyle = style.copy(color = Theme.ink),
        cursorBrush = SolidColor(Theme.signal),
        keyboardOptions = keyboardOptions,
        onKeyboardAction = onKeyboardAction,
        lineLimits = if (singleLine) TextFieldLineLimits.SingleLine else TextFieldLineLimits.MultiLine(),
        decorator = TextFieldDecorator { inner ->
            Box {
                if (state.text.isEmpty() && placeholder.isNotEmpty()) Text(placeholder, color = Theme.inkDim, style = style, maxLines = 1)
                inner()
            }
        },
    )
}

/**
 * The field made to hold `text` by changing only what differs (what is the same at the start and at the end stays as
 * it is), the caret then at `caret` (null: after what changed). Typing goes on into the field as it is: nothing the
 * user typed is put back to an older text.
 */
fun TextFieldState.become(text: String, caret: Int? = null) {
    val now = this.text
    if (now.length == text.length && now.contentEquals(text) && (caret == null || selection == TextRange(caret))) return
    val most = minOf(now.length, text.length)
    var start = 0
    while (start < most && now[start] == text[start]) start++
    var end = 0
    while (end < most - start && now[now.length - 1 - end] == text[text.length - 1 - end]) end++
    edit {
        if (start != now.length - end || start != text.length - end) replace(start, now.length - end, text.substring(start, text.length - end))
        selection = TextRange((caret ?: (text.length - end)).coerceIn(0, text.length))
    }
}
