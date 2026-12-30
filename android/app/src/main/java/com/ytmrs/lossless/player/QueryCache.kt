package com.ytmrs.lossless.player

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Coalesce identical requests without retaining a coroutine after its caller exits. */
internal class QueryCache<T : Any>(private val limit: Int, private val ttlMs: Long,
                                   private val now: () -> Long = { System.nanoTime()/1_000_000 }) {
    private val values = LinkedHashMap<String,Pair<Long,T>>(limit, .75f,true)
    private val locks = Array(64) { Mutex() }
    private var epoch = 0L

    @Synchronized fun clear() {
        epoch++
        values.clear()
    }

    suspend fun get(key: String, keep: (T) -> Boolean = { true }, load: suspend () -> T): T {
        val version = synchronized(this) { epoch }
        return locks[key.hashCode() and 63].withLock {
            synchronized(this) {
                values[key]?.let { if (now()-it.first < ttlMs) return@withLock it.second }
            }
            val result = load()
            currentCoroutineContext().ensureActive()
            synchronized(this) {
                if (epoch == version && keep(result)) {
                    values[key] = now() to result
                    if (values.size > limit) values.remove(values.keys.first())
                }
            }
            result
        }
    }
}
