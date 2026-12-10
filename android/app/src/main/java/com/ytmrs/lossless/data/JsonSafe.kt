package com.ytmrs.lossless.data

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

internal val JsonElement?.objOrNull: JsonObject?
    get() = this as? JsonObject

internal val JsonElement?.arrOrNull: JsonArray?
    get() = this as? JsonArray

internal val JsonElement?.primOrNull: JsonPrimitive?
    get() = (this as? JsonPrimitive)?.takeUnless { it is JsonNull }
