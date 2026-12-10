package com.agentswitch.kit

import com.agentswitch.kit.api.MacFileEntry
import com.agentswitch.kit.api.MacFolder
import com.agentswitch.kit.api.PathCompletion
import com.agentswitch.kit.api.PathCompletion.Split
import com.agentswitch.kit.api.PathCompletion.Tab
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Folder paths completed as zsh does (path-completion/brief.md): made-up folders only. */
class PathCompletionTests {
    private val home = listOf("Desktop", "Documents", "dev", ".config", "Downloads")

    @Test
    fun splitsAtTheLastSlashAndListsTheRightFolder() {
        assertEquals(Split("~/Desktop/", "~/Desktop/", "Pro"), PathCompletion.split("~/Desktop/Pro"))
        assertEquals(Split("/Users/", "/Users/", ""), PathCompletion.split("/Users/"))
        assertEquals(Split("~/", "~", ""), PathCompletion.split("~"))
        assertEquals(Split("~/", "~", "Des"), PathCompletion.split("Des"))
        assertEquals(Split("~/", "~", "Des"), PathCompletion.split("  Des"))
        assertEquals(Split("~/dev/a/", "~/dev/a/", "b"), PathCompletion.split("dev/a/b"))
        assertEquals(Split("~/../", "~/../", ""), PathCompletion.split("~/../"))
        assertTrue(PathCompletion.wantsHidden("~/.co"))
        assertFalse(PathCompletion.wantsHidden("~/De"))
    }

    @Test
    fun matchesInZshOrder() {
        assertEquals(listOf("Desktop"), PathCompletion.matches(home, "Des"))
        assertEquals(listOf("dev"), PathCompletion.matches(home, "dev"))
        // As typed first: `de` is only `dev`, though `Desktop` starts with it whatever the case.
        assertEquals(listOf("dev"), PathCompletion.matches(home, "de"))
        // None as typed: whatever the case.
        assertEquals(listOf("Desktop", "dev"), PathCompletion.matches(home, "DE"))
        assertEquals(listOf("Documents", "Downloads"), PathCompletion.matches(home, "DO"))
        // Not at the start: anywhere.
        assertEquals(listOf("Documents"), PathCompletion.matches(home, "ment"))
        assertEquals(listOf(".config", "Desktop", "dev", "Documents", "Downloads"), PathCompletion.matches(home, ""))
        assertEquals(emptyList(), PathCompletion.matches(home, "zz"))
    }

    @Test
    fun sharesAStartWhateverTheCase() {
        assertEquals("Do", PathCompletion.commonPrefix(listOf("Documents", "Downloads")))
        assertEquals("De", PathCompletion.commonPrefix(listOf("Desktop", "dev")))
        assertEquals("", PathCompletion.commonPrefix(emptyList()))
    }

    @Test
    fun tabWritesOneTheSharedStartOrCycles() {
        assertEquals(Tab.Write("~/Desktop/"), PathCompletion.tab("~/Des", listOf("Desktop")))
        assertEquals(Tab.Write("~/Desktop/"), PathCompletion.tab("Des", listOf("Desktop")))
        assertEquals(Tab.Write("~/Do"), PathCompletion.tab("~/D", listOf("Documents", "Downloads")))
        assertEquals(Tab.Cycle, PathCompletion.tab("~/Do", listOf("Documents", "Downloads")))
        // As long as the word, only its case set right: written (`do` → `Do`), as on the Mac and the web page.
        assertEquals(Tab.Write("~/Do"), PathCompletion.tab("~/do", listOf("Documents", "Downloads")))
        assertEquals(Tab.Cycle, PathCompletion.tab("~/ment", listOf("Documents", "Endments")))
        assertEquals(Tab.None, PathCompletion.tab("~/zz", emptyList()))
        assertEquals("~/Documents", PathCompletion.cycled("Documents", "~/"))
        assertEquals("~/Documents/", PathCompletion.taken("Documents", "~/"))
    }

    @Test
    fun onlyFoldersAndLinksToFoldersNeverLockedOnes() {
        val level = MacFolder(
            path = "/home/me", parent = "/home", home = "/home/me",
            entries = listOf(
                MacFileEntry("dev", MacFileEntry.Kind.Dir),
                MacFileEntry("notes.md", MacFileEntry.Kind.File),
                MacFileEntry("Desktop", MacFileEntry.Kind.Link, link = MacFileEntry.Link("/x/Desktop", "dir")),
                MacFileEntry("gone", MacFileEntry.Kind.Link, link = MacFileEntry.Link("/x/gone", "missing")),
                MacFileEntry(".agentswitch", MacFileEntry.Kind.Dir, locked = true),
            ),
        )
        assertEquals(listOf("dev", "Desktop"), PathCompletion.folders(level))
        assertEquals(0..2, PathCompletion.matchedRange("Desktop", "des"))
        assertNull(PathCompletion.matchedRange("Desktop", ""))
    }
}
