package org.matrix.vector.daemon.data

import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.SequenceInputStream
import java.nio.ByteBuffer
import java.nio.channels.Channels
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** What loadModule hands to bin/dex_obfuscate, and how it takes the result from it. */
class ModuleDexTest {
  @Test
  fun signaturesAreGivenAsADexHasThem() {
    val java = mapOf("de.robv.android.xposed." to "ab.cdef.", "android.app.AndroidApp" to "xYz.w")

    assertEquals(
        listOf("Lde/robv/android/xposed/", "Lab/cdef/", "Landroid/app/AndroidApp", "LxYz/w"),
        dexSignaturePairs(java),
    )
  }

  @Test
  fun aResultInPiecesIsReadWhole() {
    val pieces =
        SequenceInputStream(
            ByteArrayInputStream(byteArrayOf(1, 2)),
            ByteArrayInputStream(byteArrayOf(3, 4)),
        )
    val buffer = ByteBuffer.allocate(3)
    readFully(Channels.newChannel(pieces), buffer)

    assertArrayEquals(byteArrayOf(1, 2, 3), buffer.array())
    assertEquals(4, pieces.read())
  }

  @Test
  fun aResultThatEndsEarlyIsRefused() {
    val channel = Channels.newChannel(ByteArrayInputStream(byteArrayOf(1, 2)))

    assertThrows(IOException::class.java) { readFully(channel, ByteBuffer.allocate(3)) }
  }
}
