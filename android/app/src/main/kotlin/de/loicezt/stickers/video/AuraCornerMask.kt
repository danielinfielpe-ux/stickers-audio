package de.loicezt.stickers.video

import java.nio.ByteBuffer
import kotlin.math.ceil
import kotlin.math.sqrt
import kotlin.math.roundToInt

internal class AuraCornerMask(private val side: Int, roundness: Double) {
    private val radius = side * roundness.coerceIn(0.0, 1.0) / 2.0
    private val extent = ceil(radius).toInt()
    private val coverage = IntArray(extent * extent) { i ->
        val x = i % extent
        val y = i / extent
        val dx = radius - x - 0.5
        val dy = radius - y - 0.5
        ((radius + 0.5 - sqrt(dx * dx + dy * dy)).coerceIn(0.0, 1.0) * 255).roundToInt()
    }
    fun apply(rgba: ByteBuffer) {
        for (y in 0 until extent) for (x in 0 until extent) {
            val a = coverage[y * extent + x]
            if (a == 255) continue
            mask(rgba, x, y, a)
            mask(rgba, side - 1 - x, y, a)
            mask(rgba, x, side - 1 - y, a)
            mask(rgba, side - 1 - x, side - 1 - y, a)
        }
    }
    private fun mask(rgba: ByteBuffer, x: Int, y: Int, a: Int) {
        val i = (y * side + x) * 4
        if (a == 0) {
            for (c in 0..3) rgba.put(i + c, 0.toByte())
        } else {
            val old = rgba.get(i + 3).toInt() and 255
            rgba.put(i + 3, ((old * a + 127) / 255).toByte())
        }
    }
}
