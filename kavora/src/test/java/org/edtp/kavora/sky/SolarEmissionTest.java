/* SPDX-License-Identifier: Apache-2.0 */
package org.edtp.kavora.sky;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import org.junit.jupiter.api.Test;
import static org.junit.jupiter.api.Assertions.assertEquals;

class SolarEmissionTest {
    @Test void onlyTheCoveredEmitterSuppliesBoundaryFlux() {
        // Two full pixels and one half-covered pixel belong to a non-square emitter.
        // The dim pixels are a painted halo, with the outermost ones completely black.
        int width = 5, height = 3;
        float extent = 0.3f;
        var image = ByteBuffer.allocate(width * height * 8).order(ByteOrder.nativeOrder());
        for (int i = 0; i < width * height; i++) {
            float alpha = i == 8 ? 0.5f : 1f;
            float value = i == 2 || i == 7 || i == 8 ? alpha : (i % width == 0 ? 0f : 0.025f);
            for (int c = 0; c < 3; c++) image.putShort(Float.floatToFloat16(value));
            image.putShort(Float.floatToFloat16(alpha));
        }
        float scale = CelestialSky.prepareSolarEmission(image, width, height, extent);
        double flux = 0;
        for (int i = 0; i < width * height; i++) {
            float value = Float.float16ToFloat(image.getShort(8 * i));
            if (i != 2 && i != 7 && i != 8) assertEquals(0f, value);
            double x = extent * ((i % width + 0.5) / width - 0.5);
            double y = extent * ((i / width + 0.5) / height - 0.5);
            flux += value * scale * extent * extent / (width * height * Math.pow(1 + x * x + y * y, 2));
        }
        assertEquals(Float.float16ToFloat(image.getShort(7 * 8)) * 0.5f,
                Float.float16ToFloat(image.getShort(8 * 8)), 5e-4f);
        assertEquals(1.0, flux, 1e-6);
    }
}
