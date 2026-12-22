package com.agentswitch.android.demo

import com.agentswitch.android.settings.StorageHolder
import com.agentswitch.kit.api.RoomFile
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.StorageReport
import com.agentswitch.kit.api.StorageWords
import com.agentswitch.kit.storage.PhoneStorage

/** `storage`, `storagecleared`, `storageroom`: made-up figures; nothing real is read nor cleared (review #1115). */
object DemoStorage {
    val phone = mapOf(PhoneStorage.Part.Files to 19_293_798L, PhoneStorage.Part.Pages to 2_202_009L, PhoneStorage.Part.Temporary to 655_360L)

    val report = StorageReport(
        rooms = listOf(
            StorageReport.Room(DemoRooms.room, "接口联调", 176_160_768, 214),
            StorageReport.Room("r2", "周报", 12_582_912, 31),
            StorageReport.Room("r3", "设计评审", 4_096, 1),
        ),
        places = listOf(
            StorageReport.Place("release-update", "cache", bytes = 98_566_144, items = 1, busy = "更新正在下载或等待安装"),
            StorageReport.Place("kept-pictures", "cache", bytes = 41_943_040, items = 320),
            StorageReport.Place("attachments", "orphan", bytes = 23_068_672, items = 12),
            StorageReport.Place("uploads", "orphan", bytes = 3_145_728, items = 4),
            StorageReport.Place("room-folders", "orphan", bytes = 67_108_864, items = 3),
        ),
    )

    private fun ago(days: Long) = System.currentTimeMillis() - days * 86_400_000
    val files = RoomFiles(
        "/Users/me/AgentSwitch/room-files/demo",
        listOf(
            RoomFile("shots/clash-rules.png", 1_258_291, ago(1)),
            RoomFile("mihomo-check.md", 4_812, ago(2)),
            RoomFile("out/rules-page.png", 845_312, ago(40)),
            RoomFile("clash-v0.md", 18_022, ago(45)),
        ),
    )

    fun said(screen: String?): StorageHolder.Said? = if (screen != "storagecleared") null else StorageHolder.Said(
        StorageWords.freed(26_214_400), listOf("Closed Terminal Attachments: ${StorageWords.held("unsure", 1)}"),
    )

    /** As the service would answer: the places emptied, what went said; null: this phone's own. */
    fun clear(holder: StorageHolder, places: List<StorageReport.Place>?) {
        if (places == null) {
            holder.demo(holder.report, phone.mapValues { 0 }, StorageHolder.Said(StorageWords.freed(holder.phone.values.sum()), emptyList()))
            return
        }
        val keys = places.map { it.key }
        val now = holder.report ?: return
        holder.demo(now.copy(places = now.places.map { if (it.key in keys) it.copy(bytes = 0, items = 0) else it }), holder.phone, StorageHolder.Said(StorageWords.freed(places.sumOf { it.bytes }), emptyList()))
    }
}
