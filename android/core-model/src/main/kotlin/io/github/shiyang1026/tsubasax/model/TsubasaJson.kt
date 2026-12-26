package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.json.Json

object TsubasaJson {
    @OptIn(ExperimentalSerializationApi::class)
    val codec: Json =
        Json {
            ignoreUnknownKeys = true
            encodeDefaults = false
            explicitNulls = false
            coerceInputValues = true
        }

    @OptIn(ExperimentalSerializationApi::class)
    val prettyCodec: Json =
        Json {
            ignoreUnknownKeys = true
            encodeDefaults = false
            explicitNulls = false
            coerceInputValues = true
            prettyPrint = true
        }
}
