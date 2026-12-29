package dev.bistre.bistre_app

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/**
 * Thrown when Android reports that a persisted SAF document tree URI permission has been
 * revoked or is no longer accessible. Callers must abort without deleting local mirror files.
 */
class SafPermissionRevokedException(
    message: String,
    cause: Throwable? = null,
) : SecurityException(message, cause)

/** Thrown when a SAF document read/write fails mid-transfer and cannot be completed safely. */
class SafTransferException(
    val code: String,
    message: String,
    cause: Throwable? = null,
) : IOException(message, cause)

/**
 * Real Android `DocumentsContract` implementation of [SafWorkspaceMirror.SafTreeAccess].
 * Propagates revoked URI permissions as [SafPermissionRevokedException] instead of silently
 * returning empty listings that would wipe local workspace mirrors.
 */
internal class DocumentsContractTreeAccess(
    private val resolver: ContentResolver,
) : SafWorkspaceMirror.SafTreeAccess {
    override fun rootDocumentId(treeUri: Uri): String = try {
        DocumentsContract.getTreeDocumentId(treeUri)
    } catch (err: SecurityException) {
        throw permissionRevoked(treeUri, err)
    } catch (err: IllegalArgumentException) {
        throw SafTransferException(
            code = "saf_invalid_tree_uri",
            message = "SAF workspace access failed: Invalid document tree URI '$treeUri'. " +
                "Re-select the workspace folder.",
            cause = err,
        )
    }

    override fun listChildren(
        treeUri: Uri,
        parentDocumentId: String,
    ): List<SafWorkspaceMirror.RemoteDocumentEntry> {
        val childUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocumentId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            DocumentsContract.Document.COLUMN_SIZE,
        )
        val entries = mutableListOf<SafWorkspaceMirror.RemoteDocumentEntry>()
        try {
            val cursor = resolver.query(childUri, projection, null, null, null)
                ?: throw SafTransferException(
                    code = "saf_list_unavailable",
                    message = "SAF workspace listing failed: Provider returned a null cursor for $treeUri. " +
                        "Check that the storage provider is available and re-select the folder.",
                )
            cursor.use { c ->
                while (c.moveToNext()) {
                    val docId = c.getString(0) ?: continue
                    val name = c.getString(1) ?: continue
                    val mime = c.getString(2).orEmpty()
                    val lastMod = if (c.isNull(3)) 0L else c.getLong(3)
                    val size = if (c.isNull(4)) 0L else c.getLong(4)
                    entries.add(
                        SafWorkspaceMirror.RemoteDocumentEntry(
                            documentId = docId,
                            name = name,
                            isDirectory = mime == DocumentsContract.Document.MIME_TYPE_DIR,
                            lastModifiedMs = lastMod,
                            sizeBytes = size,
                        ),
                    )
                }
            }
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: SafTransferException) {
            throw err
        } catch (err: Throwable) {
            Log.w(
                "Bistre",
                "SAF listChildren failed for $parentDocumentId: ${err.javaClass.simpleName}: ${err.message}",
            )
            throw SafTransferException(
                code = "saf_list_failed",
                message = "SAF workspace listing failed: ${err.javaClass.simpleName}: ${err.message}. " +
                    "Verify the folder still exists and retry.",
                cause = err,
            )
        }
        return entries
    }

    override fun openInput(treeUri: Uri, documentId: String): InputStream? {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        return try {
            resolver.openInputStream(docUri)
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF openInput failed for $documentId: ${err.message}")
            null
        }
    }

    override fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream? {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        return try {
            resolver.openOutputStream(docUri, "wt")
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF openOutputTruncate failed for $documentId: ${err.message}")
            null
        }
    }

    override fun createDirectory(
        treeUri: Uri,
        parentDocumentId: String,
        displayName: String,
    ): String? {
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocumentId)
        val created = try {
            DocumentsContract.createDocument(
                resolver,
                parentUri,
                DocumentsContract.Document.MIME_TYPE_DIR,
                displayName,
            )
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF createDirectory failed for $displayName: ${err.message}")
            null
        } ?: return null
        return runCatching { DocumentsContract.getDocumentId(created) }.getOrNull()
    }

    override fun createFile(
        treeUri: Uri,
        parentDocumentId: String,
        displayName: String,
        mimeType: String,
    ): String? {
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocumentId)
        val created = try {
            DocumentsContract.createDocument(resolver, parentUri, mimeType, displayName)
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF createFile failed for $displayName: ${err.message}")
            null
        } ?: return null
        return runCatching { DocumentsContract.getDocumentId(created) }.getOrNull()
    }

    override fun deleteDocument(treeUri: Uri, documentId: String): Boolean {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
        return try {
            DocumentsContract.deleteDocument(resolver, docUri)
        } catch (err: SecurityException) {
            throw permissionRevoked(treeUri, err)
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF deleteDocument failed for $documentId: ${err.message}")
            false
        }
    }

    companion object {
        internal fun permissionRevoked(treeUri: Uri, cause: Throwable? = null): SafPermissionRevokedException =
            SafPermissionRevokedException(
                message = "SAF workspace access failed: Persisted URI permission was revoked for $treeUri. " +
                    "Re-select the workspace folder to restore access.",
                cause = cause,
            )
    }
}
