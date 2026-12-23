package com.agentswitch.android.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.support.OpenSourceLicenses

/** Where the page's texts are kept: `assets/licenses`, checked against the release by `:app:checkOpenSourceLicenses`. */
private const val FOLDER = "licenses"

/**
 * Settings › About › 开源许可 (#1124): the open-source libraries the app carries, by their licenses — the terminal's
 * (Termux's terminal-view and terminal-emulator) first, the files of others it bundles (the monospace font) last —
 * each group with its license's whole text and any notice that goes with it, a row away.
 */
@Composable
internal fun OpenSourceLicensesView() {
    val context = LocalContext.current
    val open = rememberOpen()
    val sections = remember {
        fun read(name: String) = runCatching { context.assets.open("$FOLDER/$name").bufferedReader().use { it.readText() } }.getOrDefault("")
        OpenSourceLicenses.sections(OpenSourceLicenses.parse(read("libraries.txt")), OpenSourceLicenses.parseBundled(read("bundled.txt")))
    }
    SettingsPage("Open Source Licenses", leading = { com.agentswitch.android.design.BarBack(com.agentswitch.android.rememberBack(), "About") }) {
        for (section in sections) {
            FormSection(section.title, footer = if (section.termux) TERMUX_FOOTER else null) {
                section.packages.forEachIndexed { i, pkg ->
                    FormRow(first = i == 0) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(pkg.group, color = Theme.ink, style = plain(15))
                            Text(pkg.line, color = Theme.secondaryInk, style = mono(12))
                        }
                    }
                }
                section.files.forEachIndexed { i, file ->
                    FormRow(first = i == 0 && section.packages.isEmpty()) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(file.name, color = Theme.ink, style = plain(15))
                            Text("${file.path} · ${file.version}", color = Theme.secondaryInk, style = mono(12))
                        }
                    }
                }
                for (text in section.licenses + section.notices) {
                    NavRow(OpenSourceLicenses.title(text), monoValue = false) { open(SettingsRoute.LicenseText(text)) }
                }
            }
        }
    }
}

private const val TERMUX_FOOTER =
    "终端的画面由 Termux 的 terminal-view 和 terminal-emulator（termux-app v0.118.3）绘制，二者以 Apache License 2.0 发布，" +
        "源自 Android Terminal Emulator，termux-app 没有 NOTICE 文件，Android Terminal Emulator 有，一并附上，" +
        "app 里画格子的 CellRenderer 改自 terminal-view 的 TerminalRenderer"

/** One license or notice, whole, as the library ships it; its text can be selected. */
@Composable
internal fun LicenseTextView(text: String) {
    val context = LocalContext.current
    val body = remember(text) { runCatching { context.assets.open("$FOLDER/$text.txt").bufferedReader().use { it.readText() } }.getOrNull() }
    SettingsPage(OpenSourceLicenses.title(text)) {
        FormSection {
            FormRow(first = true) {
                SelectionContainer(Modifier.weight(1f)) {
                    Text(body ?: "（没有找到 $text）", color = if (body == null) Theme.failed else Theme.ink, style = mono(11))
                }
            }
        }
    }
}
