package com.dnstt.vpn

import org.apache.commons.compress.compressors.bzip2.BZip2CompressorInputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.io.RandomAccessFile
import kotlin.math.max
import kotlin.math.min

/**
 * Applies the BSDIFF40 format used by the ETUZA release workflow.
 * Input and output are streamed in bounded buffers so low-memory phones
 * do not need to hold either APK or patch completely in RAM.
 */
internal object EtuzaBsdiff {
    private const val HEADER_SIZE = 32L
    private const val MAX_OUTPUT_SIZE = 100L * 1024L * 1024L
    private const val BUFFER_SIZE = 64 * 1024

    fun apply(
        oldFile: File,
        patchFile: File,
        outputFile: File,
        onProgress: ((Long, Long) -> Unit)? = null
    ) {
        require(oldFile.isFile && oldFile.length() > 0L) { "Installed APK is not readable" }
        require(patchFile.isFile && patchFile.length() >= HEADER_SIZE) { "Delta patch is incomplete" }

        RandomAccessFile(patchFile, "r").use { patch ->
            val header = ByteArray(HEADER_SIZE.toInt())
            patch.readFully(header)
            require(String(header, 0, 8, Charsets.US_ASCII) == "BSDIFF40") {
                "Unsupported delta patch format"
            }

            val controlLength = readOffset(header, 8)
            val diffLength = readOffset(header, 16)
            val newSize = readOffset(header, 24)
            require(controlLength > 0L && diffLength > 0L &&
                newSize > 0L && newSize <= MAX_OUTPUT_SIZE) {
                "Delta patch contains invalid sizes"
            }
            require(HEADER_SIZE + controlLength + diffLength <= patch.length()) {
                "Delta patch data is truncated"
            }

            val controlOffset = HEADER_SIZE
            val diffOffset = controlOffset + controlLength
            val extraOffset = diffOffset + diffLength

            val control = BZip2CompressorInputStream(
                SliceInputStream(patchFile, controlOffset, controlLength)
            )
            val diff = BZip2CompressorInputStream(
                SliceInputStream(patchFile, diffOffset, diffLength)
            )
            val extra = BZip2CompressorInputStream(
                SliceInputStream(patchFile, extraOffset, patch.length() - extraOffset)
            )

            try {
                RandomAccessFile(oldFile, "r").use { old ->
                    outputFile.parentFile?.mkdirs()
                    FileOutputStream(outputFile).use { output ->
                        val diffBuffer = ByteArray(BUFFER_SIZE)
                        val oldBuffer = ByteArray(BUFFER_SIZE)
                        var oldPosition = 0L
                        var newPosition = 0L
                        var writtenBytes = 0L
                        val oldLength = old.length()
                        onProgress?.invoke(0L, newSize)

                        while (newPosition < newSize) {
                            val addLength = readOffset(control)
                            val copyLength = readOffset(control)
                            val seekLength = readOffset(control)

                            require(addLength >= 0L && copyLength >= 0L &&
                                addLength + copyLength <= newSize - newPosition) {
                                "Delta patch control block is invalid"
                            }

                            var added = 0L
                            while (added < addLength) {
                                val count = min(BUFFER_SIZE.toLong(), addLength - added).toInt()
                                readFully(diff, diffBuffer, count)
                                oldBuffer.fill(0)

                                val oldStart = oldPosition + added
                                val validStart = max(0L, oldStart)
                                val bufferStart = (validStart - oldStart).coerceIn(0L, count.toLong()).toInt()
                                val available = if (validStart < oldLength) {
                                    min((count - bufferStart).toLong(), oldLength - validStart).toInt()
                                } else 0

                                if (available > 0) {
                                    old.seek(validStart)
                                    old.readFully(oldBuffer, bufferStart, available)
                                }

                                for (i in 0 until count) {
                                    val sum = (diffBuffer[i].toInt() and 0xff) +
                                        (oldBuffer[i].toInt() and 0xff)
                                    diffBuffer[i] = sum.toByte()
                                }
                                output.write(diffBuffer, 0, count)
                                added += count
                                writtenBytes += count
                                onProgress?.invoke(writtenBytes, newSize)
                            }

                            oldPosition += addLength
                            var copied = 0L
                            while (copied < copyLength) {
                                val count = min(BUFFER_SIZE.toLong(), copyLength - copied).toInt()
                                readFully(extra, diffBuffer, count)
                                output.write(diffBuffer, 0, count)
                                copied += count
                                writtenBytes += count
                                onProgress?.invoke(writtenBytes, newSize)
                            }

                            oldPosition += seekLength
                            newPosition += addLength + copyLength
                        }
                        output.fd.sync()
                        onProgress?.invoke(newSize, newSize)
                    }
                }
            } finally {
                control.close()
                diff.close()
                extra.close()
            }
        }

        require(outputFile.isFile && outputFile.length() > 0L) { "Patched APK was not created" }
    }

    private fun readOffset(input: InputStream): Long {
        val bytes = ByteArray(8)
        readFully(input, bytes, 8)
        return readOffset(bytes, 0)
    }

    private fun readOffset(bytes: ByteArray, offset: Int): Long {
        var value = (bytes[offset + 7].toInt() and 0x7f).toLong()
        for (index in 6 downTo 0) {
            value = value * 256L + (bytes[offset + index].toInt() and 0xff).toLong()
        }
        return if ((bytes[offset + 7].toInt() and 0x80) != 0) -value else value
    }

    private fun readFully(input: InputStream, target: ByteArray, length: Int) {
        var offset = 0
        while (offset < length) {
            val count = input.read(target, offset, length - offset)
            if (count < 0) throw IllegalStateException("Delta patch stream ended unexpectedly")
            if (count == 0) continue
            offset += count
        }
    }

    private class SliceInputStream(
        file: File,
        offset: Long,
        length: Long
    ) : InputStream() {
        private val source = RandomAccessFile(file, "r")
        private var remaining = length

        init {
            require(offset >= 0L && length >= 0L && offset + length <= source.length()) {
                "Delta patch block is out of range"
            }
            source.seek(offset)
        }

        override fun read(): Int {
            if (remaining <= 0L) return -1
            val value = source.read()
            if (value >= 0) remaining--
            return value
        }

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            if (remaining <= 0L) return -1
            val allowed = min(length.toLong(), remaining).toInt()
            val count = source.read(buffer, offset, allowed)
            if (count > 0) remaining -= count
            return count
        }

        override fun close() {
            source.close()
        }
    }
}
