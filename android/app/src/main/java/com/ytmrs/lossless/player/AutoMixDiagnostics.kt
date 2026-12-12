package com.ytmrs.lossless.player

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class PhraseCandidateDiagnostic(
    val outgoingCueMs: Int,
    val incomingCueMs: Int,
    val overlapDurationMs: Int,
    val localTempoA: Float?,
    val localTempoB: Float?,
    val barDurationA: Float,
    val barDurationB: Float,
    val beatConfidence: Float,
    val downbeatConfidence: Float,
    val meterA: Int?,
    val meterB: Int?,
    val phraseBoundaryA: Boolean,
    val phraseBoundaryB: Boolean,
    val sectionRoleA: String? = null,
    val sectionRoleB: String? = null,
    val vocalActivityOverlap: Float,
    val harmonicCompatibility: Float,
    val energyCompatibility: Float,
    val contentPreservation: Float,
    val estimatedArtifacts: Float,
    val scoreComponents: Map<String, Float>,
    val accepted: Boolean,
    val rejectionReason: String? = null
)

@Serializable
data class PhraseSearchDiagnostics(
    val pairEligible: Boolean,
    val gateRejectionReason: String? = null,
    val candidates: List<PhraseCandidateDiagnostic> = emptyList(),
    val bpmA: Float? = null,
    val bpmB: Float? = null,
    val tempoRatio: Float = 1f,
    val effectiveBpmB: Float? = null,
    val octaveFactor: Float = 1f,
    val beatConfidenceA: Float = 0f,
    val beatConfidenceB: Float = 0f,
    val downbeatConfidenceA: Float = 0f,
    val downbeatConfidenceB: Float = 0f,
    val meterA: Int? = null,
    val meterB: Int? = null,
    val meterConfidenceA: Float = 0f,
    val meterConfidenceB: Float = 0f,
    val phraseConfidenceA: Float = 0f,
    val phraseConfidenceB: Float = 0f,
    val tailEndMs: Long = 0L,
    val effectiveTailEndMs: Long = 0L,
    val trailingSilenceMs: Int = 0,
    val leadingSilenceMs: Int = 0,
    val naturalFadeMs: Int = 0,
    val outgoingDownbeatsMs: List<Int> = emptyList(),
    val incomingDownbeatsMs: List<Int> = emptyList(),
    val outgoingSectionChangesMs: List<Int> = emptyList(),
    val incomingSectionRisesMs: List<Int> = emptyList(),
    val selectedPlanKind: String? = null,
    val selectedBlendMs: Int = 0,
    val selectedEntrySkipMs: Int = 0,
    val selectedTempoRatio: Float = 1f
) {
    fun toJson(): String = DIAGNOSTICS_JSON.encodeToString(serializer(), this)

    fun toJsonLine(from: String, to: String): String =
        DIAGNOSTICS_JSON.encodeToString(
            PairPhraseDiagnosticRecord.serializer(),
            PairPhraseDiagnosticRecord(from = from, to = to, diagnostics = this)
        )
}

@Serializable
data class PairPhraseDiagnosticRecord(
    val from: String,
    val to: String,
    val diagnostics: PhraseSearchDiagnostics
)

@OptIn(ExperimentalSerializationApi::class)
private val DIAGNOSTICS_JSON = Json {
    encodeDefaults = true
    explicitNulls = true
}
