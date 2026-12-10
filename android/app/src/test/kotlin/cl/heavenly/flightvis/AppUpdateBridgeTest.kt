package cl.heavenly.flightvis

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class AppUpdateBridgeTest {
    @get:Rule
    val folder = TemporaryFolder()

    @Test
    fun isInsideUpdatesDir_rejectsPathsOutsideUpdatesDirectory() {
        val updates = folder.newFolder("updates")
        val outside = folder.newFile("outside.apk")
        val inside = File(updates, "flightvis-13.apk")
        inside.writeBytes(byteArrayOf(1, 2, 3))

        assertFalse(AppUpdateBridge.isInsideUpdatesDir(updates, outside))
        assertTrue(AppUpdateBridge.isInsideUpdatesDir(updates, inside))
    }
}