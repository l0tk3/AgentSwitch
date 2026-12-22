package com.agentswitch.android

import kotlin.test.Test
import kotlin.test.assertEquals

/** The tab bar's words with large text (1.5.30 on a phone: "Termi", "Dispat"). */
class TabWordsTest {
    @Test
    fun wordsKeepTheirSizeWhileThereIsRoomAndShrinkToItWhenNot() {
        assertEquals(1f, TabWords.fit(150, 40, 200f, 60f))
        assertEquals(1f, TabWords.fit(200, 60, 200f, 60f))
        assertEquals(0.5f, TabWords.fit(400, 60, 200f, 60f))
        // A wide screen: the height is what is short.
        assertEquals(0.75f, TabWords.fit(300, 80, 600f, 60f))
        assertEquals(1f, TabWords.fit(0, 0, 200f, 60f))
    }
}
