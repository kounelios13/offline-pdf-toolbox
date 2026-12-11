package com.offlinepdftoolbox.worker

import android.content.Context
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.InputSourceDto
import com.offlinepdftoolbox.bridge.JobStatusDto
import com.offlinepdftoolbox.bridge.MetadataPolicyDto
import com.offlinepdftoolbox.bridge.OperationCredentialsDto
import com.offlinepdftoolbox.bridge.OperationFailureDto
import com.offlinepdftoolbox.bridge.OperationRequestDto
import com.offlinepdftoolbox.bridge.OperationResultDto
import com.offlinepdftoolbox.bridge.OperationTypeDto
import com.offlinepdftoolbox.bridge.OutputArtifactDto
import com.offlinepdftoolbox.bridge.OutputEncryptionPolicyDto
import com.offlinepdftoolbox.bridge.ProgressEventDto
import java.io.File
import java.util.Arrays
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Listener notified when queued/running jobs emit progress, status transitions,
 * completions, or failures.
 */
interface JobEventListener {
    fun onProgress(event: ProgressEventDto)
    fun onCompleted(result: OperationResultDto)
    fun onFailed(jobId: String, failure: OperationFailureDto)
    fun onJobStatusChanged(jobId: String, status: JobStatusDto)
}

/**
 * Secret-free recovery record persisted in `filesDir/job_queue_state.json`.
 * Never stores passwords or credential byte arrays (ADR-002).
 */
data class JobRecoveryMetadataRecord(
    val jobId: String,
    val operationType: OperationTypeDto,
    val request: OperationRequestDto,
    val status: JobStatusDto,
    val createdAtEpochMs: Long,
    val interruptedAtEpochMs: Long? = null,
    val requiresReauthOnRestart: Boolean,
)

/**
 * Single-active-slot queue store & secret-free recovery repository (ADR-002, ADR-003).
 *
 * - Transient [OperationCredentialsDto] live solely in volatile memory keyed by `jobId`
 *   and are zeroized in `finally` blocks via [zeroizeCredentials] / [takeCredentials].
 * - Secret-free unresolved job requests and recovery metadata are persisted atomically
 *   to `filesDir/job_queue_state.json` via `org.json.JSONObject`.
 * - Resolved jobs (`COMPLETED`, `FAILED`, `CANCELLED`) remain in-memory only for the
 *   active session (`clearCompleted`) and are excluded from disk persistence (ADR-004).
 */
class JobQueueRepository(
    filesDir: File,
    private val clock: () -> Long = System::currentTimeMillis,
) {

    private data class JobEntry(
        val request: OperationRequestDto,
        var status: JobStatusDto,
        val createdAtEpochMs: Long,
        var interruptedAtEpochMs: Long? = null,
        var attemptToken: Long = 0L,
    )

    private val stateFile = File(filesDir, STATE_FILENAME)
    private val lock = Any()
    private val listeners = CopyOnWriteArraySet<JobEventListener>()

    private val jobsById = LinkedHashMap<String, JobEntry>()
    private val queueOrder = ArrayList<String>()
    private val credentialsByJobId = HashMap<String, MutableMap<String, ByteArray>>()
    private val cancelledJobIds = HashSet<String>()
    private val completedArtifactsByJobId = HashMap<String, List<OutputArtifactDto>>()
    private val activeCancelHooks = HashMap<String, () -> Unit>()
    private val windingDownAttemptsByJobId = HashMap<String, MutableSet<Long>>()
    private var nextAttemptToken: Long = 0L
    private var activeJobId: String? = null

    init {
        filesDir.mkdirs()
        loadPersistedState()
    }

    /**
     * Enqueues [request] and clones transient [credentials] into volatile memory.
     * Callers should immediately zeroize their own [OperationCredentialsDto] copy in `finally`.
     */
    fun enqueue(
        request: OperationRequestDto,
        credentials: OperationCredentialsDto? = null,
    ) {
        synchronized(lock) {
            val existing = jobsById[request.jobId]
            if (existing != null) {
                val canReenqueue = existing.status == JobStatusDto.INTERRUPTED ||
                    existing.status == JobStatusDto.AWAITING_AUTH
                if (!canReenqueue) {
                    throw IllegalStateException("Duplicate jobId in queue: ${request.jobId}")
                }
                cancelledJobIds.remove(request.jobId)
                completedArtifactsByJobId.remove(request.jobId)
                zeroizeCredentialsLocked(request.jobId)
                queueOrder.remove(request.jobId)
            }
            jobsById[request.jobId] = JobEntry(
                request = request,
                status = JobStatusDto.QUEUED,
                createdAtEpochMs = existing?.createdAtEpochMs ?: clock(),
                interruptedAtEpochMs = null,
                attemptToken = ++nextAttemptToken,
            )
            queueOrder.add(request.jobId)
            if (credentials != null && credentials.passwordsByInputId.isNotEmpty()) {
                val cloned = HashMap<String, ByteArray>(credentials.passwordsByInputId.size)
                for ((inputId, bytes) in credentials.passwordsByInputId) {
                    cloned[inputId] = bytes.copyOf()
                }
                credentialsByJobId[request.jobId] = cloned
            }
            persistStateLocked()
        }
        notifyStatusChanged(request.jobId, JobStatusDto.QUEUED)
    }

    fun hasQueuedJobs(): Boolean = synchronized(lock) {
        queueOrder.any { id -> jobsById[id]?.status == JobStatusDto.QUEUED }
    }

    /**
     * Polls the next `QUEUED` job in FIFO order if and only if no job is currently
     * occupying the single active slot (`RUNNING` or `CANCELLING`).
     */
    fun pollNextQueued(): OperationRequestDto? {
        val nextRequest: OperationRequestDto
        synchronized(lock) {
            val currentActive = activeJobId
            if (currentActive != null) {
                val activeStatus = jobsById[currentActive]?.status
                if (activeStatus == JobStatusDto.RUNNING || activeStatus == JobStatusDto.CANCELLING) {
                    return null
                }
                activeJobId = null
            }

            val nextId = queueOrder.firstOrNull { id ->
                jobsById[id]?.status == JobStatusDto.QUEUED
            } ?: return null

            val entry = jobsById[nextId] ?: return null
            entry.status = JobStatusDto.RUNNING
            entry.attemptToken = ++nextAttemptToken
            activeJobId = nextId
            persistStateLocked()
            nextRequest = entry.request
        }

        notifyStatusChanged(nextRequest.jobId, JobStatusDto.RUNNING)
        return nextRequest
    }

    /**
     * Transfers ownership of volatile credentials for [jobId] to the caller,
     * removing them from the repository map. Caller MUST zeroize every byte array in `finally`.
     */
    fun takeCredentials(jobId: String): OperationCredentialsDto? {
        synchronized(lock) {
            val map = credentialsByJobId.remove(jobId) ?: return null
            return OperationCredentialsDto(map)
        }
    }

    /**
     * Zeroizes and discards any volatile credentials still held for [jobId].
     */
    fun zeroizeCredentials(jobId: String, expectedAttemptToken: Long? = null) {
        synchronized(lock) {
            if (expectedAttemptToken != null && jobsById[jobId]?.attemptToken != expectedAttemptToken) {
                return
            }
            zeroizeCredentialsLocked(jobId)
        }
    }

    fun markStatus(jobId: String, status: JobStatusDto, expectedAttemptToken: Long? = null) {
        var shouldNotify = false
        synchronized(lock) {
            val entry = jobsById[jobId] ?: return
            if (expectedAttemptToken != null && entry.attemptToken != expectedAttemptToken) {
                return
            }
            if (entry.status != status) {
                if (!canTransition(entry.status, status)) {
                    return
                }
                val occupiesSlot = status == JobStatusDto.RUNNING || status == JobStatusDto.CANCELLING
                if (occupiesSlot && activeJobId != null && activeJobId != jobId) {
                    return
                }
                entry.status = status
                if (occupiesSlot) {
                    activeJobId = jobId
                }
                shouldNotify = true
            }
            if (status == JobStatusDto.INTERRUPTED && entry.interruptedAtEpochMs == null) {
                entry.interruptedAtEpochMs = clock()
            }
            if (status != JobStatusDto.RUNNING && status != JobStatusDto.CANCELLING) {
                if (activeJobId == jobId) {
                    activeJobId = null
                }
                activeCancelHooks.remove(jobId)
            }
            if (isTerminal(status) || status == JobStatusDto.INTERRUPTED) {
                zeroizeCredentialsLocked(jobId)
            }
            persistStateLocked()
        }
        if (shouldNotify) {
            notifyStatusChanged(jobId, status)
        }
    }

    private fun canTransition(from: JobStatusDto, to: JobStatusDto): Boolean = when (from to to) {
        JobStatusDto.AWAITING_AUTH to JobStatusDto.QUEUED,
        JobStatusDto.AWAITING_AUTH to JobStatusDto.CANCELLED,
        JobStatusDto.QUEUED to JobStatusDto.RUNNING,
        JobStatusDto.QUEUED to JobStatusDto.INTERRUPTED,
        JobStatusDto.QUEUED to JobStatusDto.AWAITING_AUTH,
        JobStatusDto.QUEUED to JobStatusDto.FAILED,
        JobStatusDto.QUEUED to JobStatusDto.CANCELLED,
        JobStatusDto.RUNNING to JobStatusDto.CANCELLING,
        JobStatusDto.RUNNING to JobStatusDto.COMPLETED,
        JobStatusDto.RUNNING to JobStatusDto.FAILED,
        JobStatusDto.RUNNING to JobStatusDto.INTERRUPTED,
        JobStatusDto.RUNNING to JobStatusDto.AWAITING_AUTH,
        JobStatusDto.CANCELLING to JobStatusDto.COMPLETED,
        JobStatusDto.CANCELLING to JobStatusDto.CANCELLED,
        JobStatusDto.CANCELLING to JobStatusDto.FAILED,
        JobStatusDto.CANCELLING to JobStatusDto.INTERRUPTED,
        JobStatusDto.INTERRUPTED to JobStatusDto.AWAITING_AUTH,
        JobStatusDto.INTERRUPTED to JobStatusDto.QUEUED,
        JobStatusDto.INTERRUPTED to JobStatusDto.CANCELLED -> true
        else -> false
    }

    fun markCompleted(result: OperationResultDto, expectedAttemptToken: Long? = null) {
        var emitCancelled = false
        var emitCompleted = false
        synchronized(lock) {
            val entry = jobsById[result.jobId]
            if (expectedAttemptToken != null && entry != null && entry.attemptToken != expectedAttemptToken) {
                return
            }
            if (entry != null && (entry.status == JobStatusDto.INTERRUPTED || isTerminal(entry.status))) {
                return
            }
            val wasCancelled = cancelledJobIds.contains(result.jobId) ||
                entry?.status == JobStatusDto.CANCELLING ||
                entry?.status == JobStatusDto.CANCELLED
            if (wasCancelled) {
                if (entry != null && entry.status != JobStatusDto.CANCELLED) {
                    entry.status = JobStatusDto.CANCELLED
                    emitCancelled = true
                }
                completedArtifactsByJobId.remove(result.jobId)
            } else {
                if (entry != null) {
                    entry.status = JobStatusDto.COMPLETED
                }
                completedArtifactsByJobId[result.jobId] = result.artifacts
                emitCompleted = true
            }
            if (activeJobId == result.jobId) {
                activeJobId = null
            }
            activeCancelHooks.remove(result.jobId)
            zeroizeCredentialsLocked(result.jobId)
            persistStateLocked()
        }
        if (emitCancelled) {
            notifyStatusChanged(result.jobId, JobStatusDto.CANCELLED)
        } else if (emitCompleted) {
            for (listener in listeners) {
                listener.onCompleted(result)
            }
        }
    }

    fun markFailed(
        jobId: String,
        failure: OperationFailureDto,
        expectedAttemptToken: Long? = null,
    ) {
        var emitCancelled = false
        var emitFailed = false
        synchronized(lock) {
            val entry = jobsById[jobId]
            if (expectedAttemptToken != null && entry != null && entry.attemptToken != expectedAttemptToken) {
                return
            }
            if (entry != null && (entry.status == JobStatusDto.INTERRUPTED || isTerminal(entry.status))) {
                return
            }
            val wasCancelled = cancelledJobIds.contains(jobId) ||
                entry?.status == JobStatusDto.CANCELLING ||
                entry?.status == JobStatusDto.CANCELLED
            if (wasCancelled) {
                if (entry != null && entry.status != JobStatusDto.CANCELLED) {
                    entry.status = JobStatusDto.CANCELLED
                    emitCancelled = true
                }
            } else {
                if (entry != null) {
                    entry.status = JobStatusDto.FAILED
                }
                emitFailed = true
            }
            if (activeJobId == jobId) {
                activeJobId = null
            }
            activeCancelHooks.remove(jobId)
            zeroizeCredentialsLocked(jobId)
            persistStateLocked()
        }
        if (emitCancelled) {
            notifyStatusChanged(jobId, JobStatusDto.CANCELLED)
        } else if (emitFailed) {
            for (listener in listeners) {
                listener.onFailed(jobId, failure)
            }
        }
    }

    /**
     * Requests cancellation for [jobId].
     *
     * @return `true` if [jobId] is currently occupying the active worker slot (`RUNNING` / `CANCELLING`),
     *   or `false` if it was cancelled immediately (or already terminal/absent).
     */
    fun requestCancel(jobId: String): Boolean {
        var emitCancelled = false
        var emitCancelling = false
        var hookToInvoke: (() -> Unit)? = null
        var isActiveSlot = false

        synchronized(lock) {
            cancelledJobIds.add(jobId)
            val entry = jobsById[jobId] ?: return false
            when (entry.status) {
                JobStatusDto.QUEUED,
                JobStatusDto.AWAITING_AUTH,
                JobStatusDto.INTERRUPTED -> {
                    entry.status = JobStatusDto.CANCELLED
                    zeroizeCredentialsLocked(jobId)
                    persistStateLocked()
                    emitCancelled = true
                }

                JobStatusDto.RUNNING -> {
                    entry.status = JobStatusDto.CANCELLING
                    persistStateLocked()
                    emitCancelling = true
                    isActiveSlot = true
                    hookToInvoke = activeCancelHooks[jobId]
                }

                JobStatusDto.CANCELLING -> {
                    isActiveSlot = true
                    hookToInvoke = activeCancelHooks[jobId]
                }

                JobStatusDto.COMPLETED,
                JobStatusDto.FAILED,
                JobStatusDto.CANCELLED -> Unit
            }
        }

        if (emitCancelled) {
            notifyStatusChanged(jobId, JobStatusDto.CANCELLED)
        } else if (emitCancelling) {
            notifyStatusChanged(jobId, JobStatusDto.CANCELLING)
        }
        hookToInvoke?.invoke()
        return isActiveSlot
    }

    fun isCancelled(jobId: String): Boolean = synchronized(lock) {
        cancelledJobIds.contains(jobId) ||
            jobsById[jobId]?.status == JobStatusDto.CANCELLING ||
            jobsById[jobId]?.status == JobStatusDto.CANCELLED
    }

    fun registerActiveCancelHook(jobId: String, hook: () -> Unit) {
        val alreadyCancelled: Boolean
        synchronized(lock) {
            activeCancelHooks[jobId] = hook
            alreadyCancelled = cancelledJobIds.contains(jobId) ||
                jobsById[jobId]?.status == JobStatusDto.CANCELLING
        }
        if (alreadyCancelled) {
            hook()
        }
    }

    fun clearActiveCancelHook(jobId: String, expectedAttemptToken: Long? = null) {
        synchronized(lock) {
            if (expectedAttemptToken != null && jobsById[jobId]?.attemptToken != expectedAttemptToken) {
                return
            }
            activeCancelHooks.remove(jobId)
        }
    }

    fun currentAttemptToken(jobId: String): Long = synchronized(lock) {
        jobsById[jobId]?.attemptToken ?: 0L
    }

    fun isCurrentAttempt(jobId: String, attemptToken: Long): Boolean = synchronized(lock) {
        jobsById[jobId]?.attemptToken == attemptToken
    }

    fun markAttemptWindingDown(jobId: String, attemptToken: Long) {
        synchronized(lock) {
            windingDownAttemptsByJobId.getOrPut(jobId) { HashSet() }.add(attemptToken)
        }
    }

    fun clearAttemptWindingDown(jobId: String, attemptToken: Long) {
        synchronized(lock) {
            val set = windingDownAttemptsByJobId[jobId] ?: return
            set.remove(attemptToken)
            if (set.isEmpty()) {
                windingDownAttemptsByJobId.remove(jobId)
            }
        }
    }

    fun isAttemptWindingDown(jobId: String): Boolean = synchronized(lock) {
        !windingDownAttemptsByJobId[jobId].isNullOrEmpty()
    }

    fun windingDownJobIds(): Set<String> = synchronized(lock) {
        windingDownAttemptsByJobId.keys.toSet()
    }

    /**
     * Handles WorkManager / API 35 `Service.onTimeout()` interruption cleanly:
     * transitions [jobId] to [JobStatusDto.INTERRUPTED], persists secret-free
     * recovery state, and zeroizes all volatile credentials (ADR-002, ADR-003).
     */
    fun markInterruptedOnTimeout(jobId: String, expectedAttemptToken: Long? = null) {
        var shouldEmit = false
        synchronized(lock) {
            val entry = jobsById[jobId]
            if (expectedAttemptToken != null && entry != null && entry.attemptToken != expectedAttemptToken) {
                return
            }
            if (entry != null && (entry.status == JobStatusDto.INTERRUPTED || isTerminal(entry.status))) {
                return
            }
            if (entry != null && !isTerminal(entry.status)) {
                entry.status = JobStatusDto.INTERRUPTED
                entry.interruptedAtEpochMs = clock()
                shouldEmit = true
            }
            if (activeJobId == jobId) {
                activeJobId = null
            }
            activeCancelHooks.remove(jobId)
            zeroizeCredentialsLocked(jobId)
            persistStateLocked()
        }
        if (shouldEmit) {
            notifyStatusChanged(jobId, JobStatusDto.INTERRUPTED)
        }
    }

    /**
     * Removes resolved (`COMPLETED`, `FAILED`, `CANCELLED`) jobs from in-memory
     * session state and clears completed artifact caches.
     */
    fun clearCompleted() {
        synchronized(lock) {
            val toRemove = jobsById.entries
                .filter { isTerminal(it.value.status) }
                .map { it.key }
            for (id in toRemove) {
                jobsById.remove(id)
                queueOrder.remove(id)
                cancelledJobIds.remove(id)
                completedArtifactsByJobId.remove(id)
                activeCancelHooks.remove(id)
                zeroizeCredentialsLocked(id)
            }
            persistStateLocked()
        }
    }

    fun getJobStatus(jobId: String): JobStatusDto? = synchronized(lock) {
        jobsById[jobId]?.status
    }

    fun getActiveJobId(): String? = synchronized(lock) { activeJobId }

    fun getCompletedArtifacts(jobId: String): List<OutputArtifactDto>? = synchronized(lock) {
        completedArtifactsByJobId[jobId]?.toList()
    }

    fun protectedStagingJobIds(): Set<String> = synchronized(lock) {
        jobsById.entries
            .filter {
                it.value.status == JobStatusDto.RUNNING ||
                    it.value.status == JobStatusDto.CANCELLING
            }
            .mapTo(HashSet()) { it.key }
    }

    fun getRecoveryRecords(): List<JobRecoveryMetadataRecord> = synchronized(lock) {
        queueOrder.mapNotNull { id ->
            val entry = jobsById[id] ?: return@mapNotNull null
            if (isTerminal(entry.status)) return@mapNotNull null
            JobRecoveryMetadataRecord(
                jobId = id,
                operationType = entry.request.operationType,
                request = entry.request,
                status = entry.status,
                createdAtEpochMs = entry.createdAtEpochMs,
                interruptedAtEpochMs = entry.interruptedAtEpochMs,
                requiresReauthOnRestart = entry.request.requiredAuthRole != AuthRoleDto.UNENCRYPTED,
            )
        }
    }

    fun emitProgress(event: ProgressEventDto) {
        for (listener in listeners) {
            listener.onProgress(event)
        }
    }

    fun addListener(listener: JobEventListener) {
        listeners.add(listener)
    }

    fun removeListener(listener: JobEventListener) {
        listeners.remove(listener)
    }

    private fun notifyStatusChanged(jobId: String, status: JobStatusDto) {
        for (listener in listeners) {
            listener.onJobStatusChanged(jobId, status)
        }
    }

    private fun zeroizeCredentialsLocked(jobId: String) {
        val creds = credentialsByJobId.remove(jobId) ?: return
        for (bytes in creds.values) {
            Arrays.fill(bytes, 0.toByte())
        }
        creds.clear()
    }

    private fun persistStateLocked() {
        val records = queueOrder.mapNotNull { id ->
            val entry = jobsById[id] ?: return@mapNotNull null
            if (isTerminal(entry.status)) return@mapNotNull null
            mapOf<String, Any?>(
                "jobId" to entry.request.jobId,
                "operationType" to entry.request.operationType.raw,
                "status" to entry.status.raw,
                "createdAtEpochMs" to entry.createdAtEpochMs,
                "interruptedAtEpochMs" to entry.interruptedAtEpochMs,
                "requiresReauthOnRestart" to (entry.request.requiredAuthRole != AuthRoleDto.UNENCRYPTED),
                "request" to encodeRequestMap(entry.request),
            )
        }

        val payload = mapOf<String, Any?>(
            "version" to STATE_SCHEMA_VERSION,
            "jobs" to records,
        )
        val jsonText = WorkerJsonCodec.encodeObject(payload)
        val tmpFile = File(stateFile.parentFile, "${stateFile.name}.tmp")
        tmpFile.writeText(jsonText, Charsets.UTF_8)
        if (!tmpFile.renameTo(stateFile)) {
            stateFile.writeText(jsonText, Charsets.UTF_8)
            tmpFile.delete()
        }
    }

    private fun loadPersistedState() {
        if (!stateFile.isFile) return
        val rawText = try {
            stateFile.readText(Charsets.UTF_8)
        } catch (_: Exception) {
            return
        }
        if (rawText.isBlank()) return

        val root = try {
            WorkerJsonCodec.decodeObject(rawText)
        } catch (_: Exception) {
            return
        }
        val jobsList = root["jobs"] as? List<*> ?: return
        var migratedActiveToInterrupted = false

        synchronized(lock) {
            for (item in jobsList) {
                val obj = item as? Map<*, *> ?: continue
                val reqMap = obj["request"] as? Map<*, *> ?: continue
                val request = decodeRequestMap(reqMap) ?: continue
                val rawStatus = (obj["status"] as? Number)?.toInt()
                var status = rawStatus?.let { JobStatusDto.ofRaw(it) } ?: JobStatusDto.INTERRUPTED
                var interruptedAt = (obj["interruptedAtEpochMs"] as? Number)?.toLong()
                if (status == JobStatusDto.RUNNING ||
                    status == JobStatusDto.CANCELLING ||
                    status == JobStatusDto.QUEUED
                ) {
                    status = JobStatusDto.INTERRUPTED
                    interruptedAt = interruptedAt ?: clock()
                    migratedActiveToInterrupted = true
                }
                if (isTerminal(status)) continue
                if (!jobsById.containsKey(request.jobId)) {
                    jobsById[request.jobId] = JobEntry(
                        request = request,
                        status = status,
                        createdAtEpochMs = (obj["createdAtEpochMs"] as? Number)?.toLong() ?: clock(),
                        interruptedAtEpochMs = interruptedAt,
                    )
                    queueOrder.add(request.jobId)
                }
            }
            if (migratedActiveToInterrupted) {
                persistStateLocked()
            }
        }
    }

    private fun encodeRequestMap(request: OperationRequestDto): Map<String, Any?> = mapOf(
        "jobId" to request.jobId,
        "operationType" to request.operationType.raw,
        "metadataPolicy" to request.metadataPolicy.raw,
        "outputEncryptionPolicy" to request.outputEncryptionPolicy.raw,
        "requiredAuthRole" to request.requiredAuthRole.raw,
        "paramsJson" to request.paramsJson,
        "namingPattern" to request.namingPattern,
        "inputs" to request.inputs.map { input ->
            mapOf<String, Any?>(
                "inputId" to input.inputId,
                "contentUri" to input.contentUri,
                "displayName" to input.displayName,
                "mimeType" to input.mimeType,
                "sizeBytes" to input.sizeBytes,
            )
        },
    )

    private fun decodeRequestMap(map: Map<*, *>): OperationRequestDto? {
        val jobId = map["jobId"] as? String ?: return null
        val opRaw = (map["operationType"] as? Number)?.toInt() ?: return null
        val opType = OperationTypeDto.ofRaw(opRaw) ?: return null
        val metaRaw = (map["metadataPolicy"] as? Number)?.toInt() ?: MetadataPolicyDto.REMOVE.raw
        val encRaw = (map["outputEncryptionPolicy"] as? Number)?.toInt()
            ?: OutputEncryptionPolicyDto.PRESERVE_SOURCE.raw
        val roleRaw = (map["requiredAuthRole"] as? Number)?.toInt() ?: AuthRoleDto.UNENCRYPTED.raw
        val paramsJson = map["paramsJson"] as? String ?: "{}"
        val namingPattern = map["namingPattern"] as? String ?: "{name}.pdf"

        val rawInputs = map["inputs"] as? List<*> ?: emptyList<Any?>()
        val inputs = rawInputs.mapNotNull { entry ->
            val m = entry as? Map<*, *> ?: return@mapNotNull null
            InputSourceDto(
                inputId = (m["inputId"] as? String) ?: return@mapNotNull null,
                contentUri = (m["contentUri"] as? String) ?: return@mapNotNull null,
                displayName = (m["displayName"] as? String) ?: "document.pdf",
                mimeType = (m["mimeType"] as? String) ?: "application/octet-stream",
                sizeBytes = (m["sizeBytes"] as? Number)?.toLong() ?: 0L,
            )
        }

        return OperationRequestDto(
            jobId = jobId,
            operationType = opType,
            inputs = inputs,
            metadataPolicy = MetadataPolicyDto.ofRaw(metaRaw) ?: MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.ofRaw(encRaw)
                ?: OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.ofRaw(roleRaw) ?: AuthRoleDto.UNENCRYPTED,
            paramsJson = paramsJson,
            namingPattern = namingPattern,
        )
    }

    private fun isTerminal(status: JobStatusDto): Boolean =
        status == JobStatusDto.COMPLETED ||
            status == JobStatusDto.FAILED ||
            status == JobStatusDto.CANCELLED

    companion object {
        const val STATE_FILENAME = "job_queue_state.json"
        private const val STATE_SCHEMA_VERSION = 1

        @Volatile
        private var instance: JobQueueRepository? = null

        fun getInstance(context: Context): JobQueueRepository {
            return instance ?: synchronized(this) {
                instance ?: JobQueueRepository(context.applicationContext.filesDir).also {
                    instance = it
                }
            }
        }
    }
}

/**
 * JSON codec using Android `org.json.JSONObject`/`JSONArray` on device and falling
 * back cleanly to an identical pure-Kotlin parser/serializer when running under
 * JVM unit tests where `android.jar` stubs `org.json`.
 */
internal object WorkerJsonCodec {

    private val useAndroidOrgJson: Boolean by lazy {
        try {
            val probe = org.json.JSONObject()
            probe.put("k", "v")
            val encoded: String? = probe.toString()
            probe.optString("k") == "v" && encoded?.contains("\"k\"") == true
        } catch (_: Throwable) {
            false
        }
    }

    fun encodeObject(map: Map<String, Any?>): String {
        if (useAndroidOrgJson) {
            return toOrgJsonObject(map).toString()
        }
        return StringBuilder().apply { appendValue(map) }.toString()
    }

    fun decodeObject(rawJson: String): Map<String, Any?> {
        if (useAndroidOrgJson) {
            return fromOrgJsonObject(org.json.JSONObject(rawJson))
        }
        val parsed = SimpleJsonParser(rawJson).parseRootObject()
        return parsed
    }

    private fun toOrgJsonObject(map: Map<*, *>): org.json.JSONObject {
        val obj = org.json.JSONObject()
        for ((k, v) in map) {
            val key = k?.toString() ?: continue
            obj.put(key, toOrgJsonValue(v))
        }
        return obj
    }

    private fun toOrgJsonArray(list: List<*>): org.json.JSONArray {
        val arr = org.json.JSONArray()
        for (item in list) {
            arr.put(toOrgJsonValue(item))
        }
        return arr
    }

    private fun toOrgJsonValue(value: Any?): Any = when (value) {
        null -> org.json.JSONObject.NULL
        is Map<*, *> -> toOrgJsonObject(value)
        is List<*> -> toOrgJsonArray(value)
        is Boolean, is Int, is Long, is Double, is Float, is String -> value
        else -> value.toString()
    }

    private fun fromOrgJsonObject(obj: org.json.JSONObject): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            val v = obj.opt(key)
            out[key] = fromOrgJsonValue(v)
        }
        return out
    }

    private fun fromOrgJsonArray(arr: org.json.JSONArray): List<Any?> {
        val out = ArrayList<Any?>(arr.length())
        for (i in 0 until arr.length()) {
            out.add(fromOrgJsonValue(arr.opt(i)))
        }
        return out
    }

    private fun fromOrgJsonValue(value: Any?): Any? = when (value) {
        null, org.json.JSONObject.NULL -> null
        is org.json.JSONObject -> fromOrgJsonObject(value)
        is org.json.JSONArray -> fromOrgJsonArray(value)
        else -> value
    }

    private fun StringBuilder.appendValue(value: Any?) {
        when (value) {
            null -> append("null")
            is Boolean -> append(if (value) "true" else "false")
            is Number -> append(value.toString())
            is String -> appendEscapedString(value)
            is Map<*, *> -> {
                append('{')
                var first = true
                for ((k, v) in value) {
                    if (!first) append(',')
                    first = false
                    appendEscapedString(k?.toString() ?: "")
                    append(':')
                    appendValue(v)
                }
                append('}')
            }
            is List<*> -> {
                append('[')
                for ((idx, item) in value.withIndex()) {
                    if (idx > 0) append(',')
                    appendValue(item)
                }
                append(']')
            }
            else -> appendEscapedString(value.toString())
        }
    }

    private fun StringBuilder.appendEscapedString(s: String) {
        append('"')
        for (ch in s) {
            when (ch) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\b' -> append("\\b")
                '\u000C' -> append("\\f")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                else -> if (ch.code < 0x20) {
                    append("\\u%04x".format(ch.code))
                } else {
                    append(ch)
                }
            }
        }
        append('"')
    }

    private class SimpleJsonParser(private val src: String) {
        private var pos = 0

        fun parseRootObject(): Map<String, Any?> {
            skipWs()
            val obj = parseObject()
            skipWs()
            if (pos != src.length) {
                throw IllegalArgumentException("Unexpected trailing JSON content")
            }
            return obj
        }

        private fun parseValue(): Any? {
            skipWs()
            if (pos >= src.length) throw IllegalArgumentException("Unexpected end of JSON")
            return when (val c = src[pos]) {
                '{' -> parseObject()
                '[' -> parseArray()
                '"' -> parseString()
                't', 'f' -> parseBoolean()
                'n' -> parseNull()
                '-', in '0'..'9' -> parseNumber()
                else -> throw IllegalArgumentException("Unexpected JSON char at $pos: $c")
            }
        }

        private fun parseObject(): Map<String, Any?> {
            expect('{')
            skipWs()
            val map = LinkedHashMap<String, Any?>()
            if (peek('}')) {
                pos++
                return map
            }
            while (true) {
                skipWs()
                val key = parseString()
                skipWs()
                expect(':')
                val value = parseValue()
                map[key] = value
                skipWs()
                when {
                    peek(',') -> pos++
                    peek('}') -> {
                        pos++
                        return map
                    }
                    else -> throw IllegalArgumentException("Expected ',' or '}' in JSON object")
                }
            }
        }

        private fun parseArray(): List<Any?> {
            expect('[')
            skipWs()
            val list = ArrayList<Any?>()
            if (peek(']')) {
                pos++
                return list
            }
            while (true) {
                list.add(parseValue())
                skipWs()
                when {
                    peek(',') -> pos++
                    peek(']') -> {
                        pos++
                        return list
                    }
                    else -> throw IllegalArgumentException("Expected ',' or ']' in JSON array")
                }
            }
        }

        private fun parseString(): String {
            expect('"')
            val sb = StringBuilder()
            while (pos < src.length) {
                val c = src[pos++]
                when (c) {
                    '"' -> return sb.toString()
                    '\\' -> {
                        if (pos >= src.length) throw IllegalArgumentException("Unterminated escape")
                        when (val esc = src[pos++]) {
                            '"' -> sb.append('"')
                            '\\' -> sb.append('\\')
                            '/' -> sb.append('/')
                            'b' -> sb.append('\b')
                            'f' -> sb.append('\u000C')
                            'n' -> sb.append('\n')
                            'r' -> sb.append('\r')
                            't' -> sb.append('\t')
                            'u' -> {
                                if (pos + 4 > src.length) {
                                    throw IllegalArgumentException("Invalid unicode escape")
                                }
                                val code = src.substring(pos, pos + 4).toInt(16)
                                pos += 4
                                sb.append(code.toChar())
                            }
                            else -> throw IllegalArgumentException("Invalid escape: \\$esc")
                        }
                    }
                    else -> sb.append(c)
                }
            }
            throw IllegalArgumentException("Unterminated JSON string")
        }

        private fun parseBoolean(): Boolean {
            return if (src.startsWith("true", pos)) {
                pos += 4
                true
            } else if (src.startsWith("false", pos)) {
                pos += 5
                false
            } else {
                throw IllegalArgumentException("Invalid boolean")
            }
        }

        private fun parseNull(): Any? {
            if (src.startsWith("null", pos)) {
                pos += 4
                return null
            }
            throw IllegalArgumentException("Invalid null")
        }

        private fun parseNumber(): Number {
            val start = pos
            if (src[pos] == '-') pos++
            while (pos < src.length && src[pos].isDigit()) pos++
            var isFloat = false
            if (pos < src.length && src[pos] == '.') {
                isFloat = true
                pos++
                while (pos < src.length && src[pos].isDigit()) pos++
            }
            if (pos < src.length && (src[pos] == 'e' || src[pos] == 'E')) {
                isFloat = true
                pos++
                if (pos < src.length && (src[pos] == '+' || src[pos] == '-')) pos++
                while (pos < src.length && src[pos].isDigit()) pos++
            }
            val token = src.substring(start, pos)
            return if (isFloat) token.toDouble() else token.toLong()
        }

        private fun skipWs() {
            while (pos < src.length && src[pos].isWhitespace()) pos++
        }

        private fun expect(ch: Char) {
            if (pos >= src.length || src[pos] != ch) {
                throw IllegalArgumentException("Expected '$ch' at $pos")
            }
            pos++
        }

        private fun peek(ch: Char): Boolean = pos < src.length && src[pos] == ch
    }
}
