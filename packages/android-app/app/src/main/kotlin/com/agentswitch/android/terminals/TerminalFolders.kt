package com.agentswitch.android.terminals

/**
 * The New Terminal sheet's folder, kept for each Mac under its fingerprint (lead #4448): a path of one Mac is nothing on
 * another. A Mac with none kept gives "" — never another's.
 */
class TerminalFolders(private val read: (String) -> String?, private val write: (String, String?) -> Unit) {
    fun folder(mac: String?): String = mac?.let { read(key(it)) }.orEmpty()

    fun keep(folder: String, mac: String?) { if (mac != null) write(key(mac), folder) }

    /** The Mac was removed. */
    fun forget(mac: String) = write(key(mac), null)

    /** The one folder kept before for all Macs goes to [current], the Mac the app first opens on after the update, and is then gone. */
    fun adopt(current: String?) {
        val old = read(before) ?: return
        if (current != null && read(key(current)) == null) write(key(current), old)
        write(before, null)
    }

    companion object {
        const val before = "terminal.folder"
        fun key(mac: String) = "$before.$mac"
    }
}
