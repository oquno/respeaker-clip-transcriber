package com.oquno.respeaker_clip_transcriber.localtranscriber

/**
 * JNI bindings to libtinyasr_jni.so (dkaraush/tinyasr, Apache-2.0).
 */
internal object TinyAsrNative {
    @Volatile
    private var loadError: Throwable? = null

    init {
        try {
            System.loadLibrary("tinyasr_jni")
        } catch (t: Throwable) {
            loadError = t
        }
    }

    val isAvailable: Boolean
        get() = loadError == null

    val unavailableReason: String?
        get() = loadError?.let { "${it.javaClass.simpleName}: ${it.message}" }

    @JvmStatic external fun nativeVersion(): Int
    @JvmStatic external fun nativeLoadFile(asrPath: String, vadPath: String, errOut: Array<String?>): Long
    @JvmStatic external fun nativeSetParaFile(modelHandle: Long, paraPath: String, errOut: Array<String?>): Boolean
    @JvmStatic external fun nativeSetThreads(modelHandle: Long, threads: Int)
    @JvmStatic external fun nativeFreeModel(modelHandle: Long)
    @JvmStatic external fun nativeFileNew(modelHandle: Long, lang: String, beam: Int, errOut: Array<String?>): Long
    @JvmStatic external fun nativeFilePushPcm16(fileHandle: Long, pcm16: ByteArray, offset: Int, length: Int)
    @JvmStatic external fun nativeFileFinish(fileHandle: Long)
    @JvmStatic external fun nativeFileNextBytes(fileHandle: Long): ByteArray?
    @JvmStatic external fun nativeFileProgress(fileHandle: Long): Float
    @JvmStatic external fun nativeFileFree(fileHandle: Long)
}
