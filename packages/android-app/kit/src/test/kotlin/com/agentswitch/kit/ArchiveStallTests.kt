package com.agentswitch.kit
import com.agentswitch.kit.api.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.test.*
import kotlin.test.*
import java.nio.file.Files

/** An archive that stops coming in the middle ends as a failure and leaves nothing; a slow one goes on (review #4442, #4443). */
@OptIn(ExperimentalCoroutinesApi::class)
class ArchiveStallTests {
    @Test fun stalledAfterGoodHeaders() = transfer(true)
    @Test fun slowStillMoving() = transfer(false)
    private fun transfer(stall: Boolean) = runBlocking {
        val scheduler=TestCoroutineScheduler()
        val dir=Files.createTempDirectory("stall").toFile()
        val file=java.io.File(dir,"test.zip")
        val stuck=CompletableDeferred<Unit>()
        val transport=object:HTTPTransport {
            override suspend fun send(request:HTTPRequest): Pair<ByteArray,HTTPResponse> = error("unexpected")
            override suspend fun <T> stream(request:HTTPRequest, read:suspend (HTTPResponse,Flow<ByteArray>)->T):T =
                read(HTTPResponse(200),flow {
                    emit(ByteArray(65536))
                    stuck.complete(Unit)
                    if(stall) awaitCancellation()
                    repeat(4) { delay(100000); emit(ByteArray(1024)) }
                })
        }
        val api=AgentSwitchAPI(endpoints=FixedEndpoint(APIEndpoint(host="192.0.2.1",port=4713,kind=EndpointKind.Lan)),transport=transport,token="fake")
        var caught: Throwable? = null
        val task=launch(StandardTestDispatcher(scheduler)) { caught=runCatching { api.exportRoom("r",file) }.exceptionOrNull() }
        try {
            withTimeout(5000) { while(!stuck.isCompleted || file.length()<65536L) {scheduler.runCurrent();delay(2)} }
            scheduler.advanceTimeBy(600000)
            scheduler.runCurrent()
            if (!stall) {
                withTimeout(5000) { while(!task.isCompleted) {scheduler.runCurrent(); delay(2)} }
                assertNull(caught)
                assertEquals(65536L + 4*1024L, file.length())
                return@runBlocking
            }
            assertFalse(task.isActive,"stalled after 600s, bytes on disk: ${file.length()}")
            assertTrue(caught != null && caught !is CancellationException,"ordinary timeouts need an error result for the page")
            assertFalse(file.exists())
        } finally { task.cancel(); withTimeout(5000) { while (!task.isCompleted) {scheduler.runCurrent(); delay(2)} }; dir.deleteRecursively() }
    }
}
