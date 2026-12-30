package com.oquno.respeaker_clip_transcriber.export

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/**
 * Read-only ContentProvider for sharing exported transcript files (.txt / .md)
 * with external apps such as Google Drive, Obsidian, Gmail, etc.
 */
class TranscriptExportProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String {
        val name = parseSafeFileName(uri) ?: return "text/plain"
        return if (name.endsWith(".md", ignoreCase = true)) "text/markdown" else "text/plain"
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? {
        val file = resolveFile(uri) ?: return null
        val cols = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(cols, 1)
        val row = Array<Any?>(cols.size) { index ->
            when (cols[index]) {
                OpenableColumns.DISPLAY_NAME -> file.name
                OpenableColumns.SIZE -> file.length()
                else -> null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") {
            throw SecurityException("Read-only provider")
        }
        val file = resolveFile(uri) ?: throw FileNotFoundException("Not found: $uri")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?
    ): Int = 0

    private fun resolveFile(uri: Uri): File? {
        val ctx = context ?: return null
        val safeName = parseSafeFileName(uri) ?: return null
        val dir = shareDir(ctx)
        val candidate = File(dir, safeName)
        val dirCanon = dir.canonicalFile
        val fileCanon = candidate.canonicalFile
        if (fileCanon.parentFile != dirCanon || !fileCanon.isFile) return null
        return fileCanon
    }

    companion object {
        private val SAFE_NAME_REGEX = Regex("^[A-Za-z0-9._\\-]{1,120}$")

        fun authority(context: android.content.Context): String =
            "${context.packageName}.export_provider"

        fun shareDir(context: android.content.Context): File =
            File(context.cacheDir, "shared_transcripts").apply { mkdirs() }

        fun uriFor(context: android.content.Context, fileName: String): Uri =
            Uri.Builder()
                .scheme("content")
                .authority(authority(context))
                .appendPath(fileName)
                .build()

        internal fun parseSafeFileName(uri: Uri): String? {
            val segments = uri.pathSegments
            if (segments.size != 1) return null
            val name = segments[0]
            if (name == "." || name == ".." || !SAFE_NAME_REGEX.matches(name)) return null
            return name
        }
    }
}
