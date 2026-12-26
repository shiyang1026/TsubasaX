package io.github.shiyang1026.tsubasax.data.storage

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

object AtomicFileWriter {
    fun writeBytes(
        target: File,
        bytes: ByteArray,
    ) {
        val parent = target.parentFile
        if (parent != null && !parent.exists() && !parent.mkdirs()) {
            throw IOException("Failed to create parent directory: ${parent.absolutePath}")
        }
        val temp = File.createTempFile("${target.name}.", ".tmp", parent)
        try {
            FileOutputStream(temp).use { fos ->
                fos.write(bytes)
                fos.flush()
                fos.fd.sync()
            }
            moveAtomically(temp, target)
        } catch (ex: IOException) {
            temp.delete()
            throw ex
        }
    }

    fun moveAtomically(
        source: File,
        target: File,
    ) {
        try {
            Files.move(
                source.toPath(),
                target.toPath(),
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(
                source.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
        }
    }
}
