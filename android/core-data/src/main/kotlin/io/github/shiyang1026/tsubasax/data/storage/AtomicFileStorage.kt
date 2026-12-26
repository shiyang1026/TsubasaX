package io.github.shiyang1026.tsubasax.data.storage

import androidx.datastore.core.InterProcessCoordinator
import androidx.datastore.core.ReadScope
import androidx.datastore.core.Serializer
import androidx.datastore.core.Storage
import androidx.datastore.core.StorageConnection
import androidx.datastore.core.WriteScope
import androidx.datastore.core.createSingleProcessCoordinator
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.util.concurrent.atomic.AtomicBoolean

// Custom DataStore Storage using NIO Files.move(REPLACE_EXISTING) so corruption replacement works on
// both Android and Windows JVM tests.
internal class AtomicFileStorage<T>(
    private val serializer: Serializer<T>,
    private val produceFile: () -> File,
) : Storage<T> {
    override fun createConnection(): StorageConnection<T> {
        val file = produceFile().canonicalFile
        return AtomicFileStorageConnection(
            file = file,
            serializer = serializer,
            coordinator = createSingleProcessCoordinator(file),
        )
    }
}

private class AtomicFileStorageConnection<T>(
    private val file: File,
    private val serializer: Serializer<T>,
    override val coordinator: InterProcessCoordinator,
) : StorageConnection<T> {
    private val closed = AtomicBoolean(false)
    private val transactionMutex = Mutex()

    override suspend fun <R> readScope(block: suspend ReadScope<T>.(locked: Boolean) -> R): R {
        checkNotClosed()
        val locked = transactionMutex.tryLock()
        try {
            val scope = AtomicFileReadScope(file, serializer)
            try {
                return scope.block(locked)
            } finally {
                scope.close()
            }
        } finally {
            if (locked) {
                transactionMutex.unlock()
            }
        }
    }

    override suspend fun writeScope(block: suspend WriteScope<T>.() -> Unit) {
        checkNotClosed()
        transactionMutex.withLock {
            val scope = AtomicFileWriteScope(file, serializer)
            try {
                scope.block()
            } finally {
                scope.close()
            }
        }
    }

    override fun close() {
        closed.set(true)
    }

    private fun checkNotClosed() {
        check(!closed.get()) { "StorageConnection has already been disposed." }
    }
}

private open class AtomicFileReadScope<T>(
    protected val file: File,
    protected val serializer: Serializer<T>,
) : ReadScope<T> {
    private val closed = AtomicBoolean(false)

    override suspend fun readData(): T {
        checkNotClosed()
        if (!file.exists()) {
            return serializer.defaultValue
        }
        return try {
            FileInputStream(file).use { input ->
                serializer.readFrom(input)
            }
        } catch (_: FileNotFoundException) {
            serializer.defaultValue
        }
    }

    override fun close() {
        closed.set(true)
    }

    protected fun checkNotClosed() {
        check(!closed.get()) { "Scope has already been closed." }
    }
}

private class AtomicFileWriteScope<T>(
    file: File,
    serializer: Serializer<T>,
) : AtomicFileReadScope<T>(file, serializer),
    WriteScope<T> {
    override suspend fun writeData(value: T) {
        checkNotClosed()
        val buffer = ByteArrayOutputStream()
        serializer.writeTo(value, buffer)
        AtomicFileWriter.writeBytes(file, buffer.toByteArray())
    }
}
