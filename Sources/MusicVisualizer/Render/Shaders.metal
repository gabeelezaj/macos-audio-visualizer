#include <metal_stdlib>
using namespace metal;

// Layout must match Uniforms in Renderer.swift (24 floats, then 4 float4s).
struct Uniforms {
    float2 resolution;
    float time;
    float dt;
    float level;
    float bass;
    float mid;
    float treble;
    float beat;
    float beatPhase;
    float tempoPhase;      // continuous, one unit per beat at the tracked tempo
    float bpm;             // 0 until a tempo is established
    float road;            // Horizon's rows passing underneath, 0...1
    float trail;
    float hue;
    float edrScale;
    float aspect;
    float stereoWidth;     // 0 = mono, 1+ = wide
    float balance;         // -1 hard left ... +1 hard right
    float idle;            // 1 while the idle animation is driving things
    float spectrogramCursor;
    float tempoConfidence;
    float travel;          // distance flown: bass-driven speed, integrated over time
    float pad1;
    float4 palette[4];
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;      // 0...1, y up
};

// ---------------------------------------------------------------- fullscreen
vertex VertexOut fullscreen_vertex(uint vid [[vertex_id]]) {
    const float2 corners[3] = { float2(-1.0, -3.0), float2(-1.0, 1.0), float2(3.0, 1.0) };
    VertexOut out;
    float2 p = corners[vid];
    out.position = float4(p, 0.0, 1.0);
    out.uv = p * 0.5 + 0.5;
    return out;
}

// ------------------------------------------------------------------- helpers
constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
/// The spectrogram is a ring buffer in its vertical axis, so time must wrap.
constexpr sampler historySampler(filter::linear, s_address::clamp_to_edge, t_address::repeat);

static inline float2 hash22(float2 p) {
    float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.xx + p3.yz) * p3.zy);
}

static inline float hash21(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float fbm(float2 p, int octaves) {
    float value = 0.0;
    float amplitude = 0.5;
    float2x2 rot = float2x2(0.8, 0.6, -0.6, 0.8);
    for (int i = 0; i < octaves; ++i) {
        value += amplitude * valueNoise(p);
        p = rot * p * 2.02;
        amplitude *= 0.5;
    }
    return value;
}

/// Four-stop gradient with wrap-around so `t` can run continuously.
static inline float3 paletteColor(float t, constant Uniforms &u) {
    t = fract(t + u.hue);
    float scaled = t * 4.0;
    int index = int(floor(scaled)) & 3;
    int next = (index + 1) & 3;
    float f = fract(scaled);
    f = f * f * (3.0 - 2.0 * f);
    return mix(u.palette[index].rgb, u.palette[next].rgb, f);
}

/// Both data textures carry left in .r and right in .g. Rows arrive already drawn as fine,
/// smooth curves (see `CurveRow`), so one linear lookup reads them without corners.
static inline float2 spectrumStereo(texture2d<float> spectrum, float t) {
    return spectrum.sample(linearSampler, float2(clamp(t, 0.0, 1.0), 0.5)).rg;
}

static inline float spectrumAt(texture2d<float> spectrum, float t) {
    float2 lr = spectrumStereo(spectrum, t);
    return (lr.x + lr.y) * 0.5;
}

/// Five-tap blur across neighbouring bands.
///
/// Reading one band per pixel turns the FFT's natural bin-to-bin jitter into hard
/// vertical banding wherever the spectrum is mapped across space. Anything smooth
/// and organic samples through here instead.
static inline float spectrumSmooth(texture2d<float> spectrum, float t, float radius) {
    float sum = spectrumAt(spectrum, t) * 0.34;
    sum += (spectrumAt(spectrum, t - radius) + spectrumAt(spectrum, t + radius)) * 0.22;
    sum += (spectrumAt(spectrum, t - radius * 2.0) + spectrumAt(spectrum, t + radius * 2.0)) * 0.11;
    return sum;
}

static inline float2 waveStereo(texture2d<float> wave, float t) {
    return wave.sample(linearSampler, float2(clamp(t, 0.0, 1.0), 0.5)).rg;
}

/// Centred, aspect-corrected coordinates: y in -0.5...0.5.
static inline float2 centred(float2 uv, constant Uniforms &u) {
    float2 p = uv - 0.5;
    p.x *= u.aspect;
    return p;
}

/// Line wherever `value` crosses an integer, a set number of pixels wide however far
/// away it is. `perPixel` is how much `value` changes from one pixel to the next; lines
/// closer together than a few pixels fade out instead of merging into a white sheet.
static inline float pixelLine(float value, float perPixel, float width) {
    float d = abs(fract(value + 0.5) - 0.5) / max(perPixel, 1e-6);
    return smoothstep(width * 0.5 + 0.8, max(0.0, width * 0.5 - 0.8), d) * smoothstep(0.34, 0.06, perPixel);
}

static inline float segmentDistance(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    return length(p - a - ab * saturate(dot(p - a, ab) / max(dot(ab, ab), 1e-12)));
}

/// Small round stars on a jittered lattice.
static inline float starField(float2 p, float time) {
    float2 grid = p * 34.0;
    float2 cell = floor(grid);
    float2 local = fract(grid) - 0.5 - (hash22(cell + 5.0) - 0.5) * 0.72;
    float rarity = hash21(cell + 11.0);
    float twinkle = 0.55 + 0.45 * sin(time * 1.6 + rarity * 400.0);
    return step(0.88, rarity) * 0.0014 / (dot(local, local) + 0.0014) * twinkle * smoothstep(0.5, 0.2, length(local));
}

// ================================================================== 1. AURORA
// Curtains of light over dark hills, doubled in a still lake.
static inline float3 auroraSky(float2 p, constant Uniforms &u, texture2d<float> spectrum) {
    float t = u.time * 0.05 + u.travel * 0.012;
    float3 color = u.palette[0].rgb * mix(0.55, 0.10, saturate(p.y * 1.4 + 0.45));
    color += float3(0.80, 0.87, 1.0) * starField(p + 7.0, u.time) * 0.55 * smoothstep(-0.10, 0.30, p.y);

    const int curtainCount = 4;
    float along = p.x / u.aspect;
    for (int i = 0; i < curtainCount; ++i) {
        float fi = float(i);
        float x = p.x * (1.0 + fi * 0.12) + fi * 3.7;

        // The hem folds back and forth; the rays follow the same folds.
        float fold = valueNoise(float2(x * 1.4 + t * 1.6, fi * 9.0 + t)) - 0.5;
        float hem = -0.13 + fi * 0.115 + fold * (0.25 + u.bass * 0.10)
                  + 0.035 * sin(x * 3.1 - t * 4.0 + fi * 2.0) + u.balance * along * 0.10;
        float height = p.y - hem;
        if (height < -0.08) { continue; }       // below the hem there is only darkness

        // Each curtain owns a slice of the spectrum, spread along its length, so a
        // note lights the part of the sky that belongs to it.
        float band = spectrumSmooth(spectrum, 0.09 + fi * 0.23 + along * 0.20, 0.022);
        float energy = band * (0.35 + 0.65 * band);

        float weave = x + fold * 0.9;
        float broad = valueNoise(float2(weave * 7.0 + t * 2.0, fi * 5.0 + t * 1.5));
        float fine = valueNoise(float2(weave * 46.0 - t * 3.0, fi * 3.0 + t * 3.0));
        float rays = broad * broad * (0.55 + 1.05 * fine);

        // Rays start at slightly different heights, so the hem is a fringe, not a wire.
        height += (fine - 0.5) * 0.022;
        float reach = 0.045 + energy * 0.20 + rays * (0.06 + energy * 0.24);
        float light = height > 0.0 ? exp(-height / reach) : exp(height / 0.014);
        float rim = exp(-abs(height) / 0.010) * rays * 0.7;

        // Green at the foot, another color altogether at the top, like the real thing.
        float climb = smoothstep(0.0, 1.0, height / (reach * 2.6));
        float3 tint = mix(paletteColor(0.23 + fi * 0.03, u), paletteColor(0.50 + fi * 0.03, u), climb);
        color += tint * (light * (0.12 + rays * 1.5) + rim) * (0.12 + energy * 1.45 + u.beat * 0.06);
    }
    return color;
}

fragment float4 aurora_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    float2 p = centred(in.uv, u);
    const float shore = -0.245;
    float pixel = 1.0 / u.resolution.y;
    float depth = shore - p.y;

    // Below the shore, look up at the sky again through gently moving water.
    float2 q = p;
    if (depth > 0.0) {
        float far = 1.0 / (depth + 0.035);
        float swell = valueNoise(float2(p.x * 5.0 + u.time * 0.15, far * 2.6 + u.time * 0.55)) - 0.5;
        float chop = valueNoise(float2(p.x * 26.0, far * 8.0 + u.time * 1.3)) - 0.5;
        q.y = shore + depth * 1.35 + (swell * 0.10 + chop * 0.035) * smoothstep(0.0, 0.10, depth);
        q.x += (swell * 0.05 + chop * 0.03) * smoothstep(0.0, 0.12, depth);
    }

    float3 color = auroraSky(q, u, spectrum);

    // Hills along the far shore; measured after mirroring, so they reflect too.
    float hills = shore + 0.010 + 0.075 * fbm(float2(q.x * 2.1 + 9.0, 3.0), 5) * smoothstep(-0.2, 0.7, abs(q.x) + 0.15);
    float land = smoothstep(pixel, -pixel, q.y - hills);
    color = mix(color, u.palette[0].rgb * 0.10, land);

    if (depth > 0.0) {
        color *= mix(0.62, 0.30, saturate(depth * 3.5));
        color += paletteColor(0.25, u) * exp(-depth * 60.0) * (0.03 + u.level * 0.10);
    }
    color *= 1.0 - 0.40 * smoothstep(0.50, 1.10, length(p));
    return float4(color, 1.0);
}

// ==================================================================== 2. BARS
// Frequency bars. Left channel above the line, right below.
fragment float4 bars_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    const float barCount = 64.0;
    const float middle = 0.006;                 // half the dark gap along the centre line
    const float margin = 0.035;
    float2 uv = in.uv;
    float across = (uv.x - margin) / (1.0 - 2.0 * margin);
    float3 color = u.palette[0].rgb * 0.07;

    // Colored light thrown on the wall behind the bars, following their outline.
    float away = abs(uv.y - 0.5);
    float2 near = spectrumStereo(spectrum, across);
    float behind = spectrumSmooth(spectrum, across, 0.035) * 0.6 + (uv.y >= 0.5 ? near.x : near.y) * 0.4;
    color += paletteColor(0.20 + saturate(across) * 0.42, u) * behind
           * exp(-max(0.0, away - behind * 0.30) * 7.5) * (0.24 + u.beat * 0.10);

    if (across > 0.0 && across < 1.0) {
        float slot = across * barCount;
        float centre = (floor(slot) + 0.5) / barCount;
        float slotWidth = u.aspect * (1.0 - 2.0 * margin) / barCount;
        float x = (fract(slot) - 0.5) * slotWidth;
        float halfWidth = slotWidth * 0.34;

        float2 bands = max(spectrumStereo(spectrum, centre),
                           max(spectrumStereo(spectrum, centre - 0.25 / barCount),
                               spectrumStereo(spectrum, centre + 0.25 / barCount)));
        bool upper = uv.y >= 0.5;
        float value = pow(saturate(upper ? bands.r : bands.g), 0.95);

        float y = abs(uv.y - 0.5) - middle;
        float pixel = 1.0 / u.resolution.y;
        const float reach = 0.42;
        float tall = max(value * reach, halfWidth * 0.5);

        // Rounded box, square at the centre line and round at the tip.
        float2 q = float2(abs(x) - halfWidth * 0.45, y - (tall - halfWidth * 0.55));
        float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - halfWidth * 0.55;
        float bar = smoothstep(pixel, -pixel, distance) * smoothstep(-pixel, pixel, y);

        float3 tint = paletteColor(0.20 + centre * 0.42, u);
        float rise = saturate(y / tall);
        // Shaded like a glass tube: bright down the middle, darker where it turns away.
        float side = x / halfWidth;
        float tube = 1.0 - 0.55 * side * side + 0.35 * exp(-pow((side + 0.38) * 5.0, 2.0));
        color *= 1.0 - bar * 0.7;
        color += tint * bar * tube * mix(0.20, 1.10, rise * rise) * (0.55 + value * 0.65);
        color += mix(tint, float3(1.0), 0.35) * bar * smoothstep(0.045, 0.0, tall - y) * (0.30 + u.beat * 0.6) * value;
    }

    color *= 1.0 - 0.25 * smoothstep(0.55, 1.1, length(centred(uv, u)));
    return float4(color, 1.0);
}

// ================================================================ 3. WAVEFORM
// Two glowing strings, one per channel, with a veil of finer strands woven behind them.

/// The slow part of the wave: the strands follow this, so they stay silky.
static inline float slowWave(texture2d<float> wave, float x) {
    const float s = 1.0 / 90.0;
    float2 sum = waveStereo(wave, x) * 0.36 + (waveStereo(wave, x - s) + waveStereo(wave, x + s)) * 0.32;
    return (sum.x + sum.y) * 0.5;
}

fragment float4 waveform_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    float2 uv = in.uv;
    float2 p = float2(uv.x * u.aspect, uv.y - 0.5);
    // Loud music swings the string wider. Past a point it shouldn't also shine brighter:
    // more light over more of the screen, moving faster, is what reads as flashing.
    float light = min(u.level, 0.60);
    float amplitude = 0.25 + min(u.level, 0.90) * 0.17;
    float pixel = 1.0 / u.resolution.y;
    float width = max(pixel * 1.1, 0.0016 + 0.0016 * light + u.beat * 0.0012);

    // True distance to the curve, not just the vertical gap: steep parts would
    // otherwise come out thin and broken up.
    const int reach = 5;
    const float step = 1.0 / 512.0;
    float2 nearest = float2(1.0);
    float2 previous = float2(0.0);
    for (int i = -reach; i <= reach; ++i) {
        float x = uv.x + float(i) * step;
        // Pinned at both ends like a string, rather than cut off by the window.
        float hold = smoothstep(0.0, 0.16, x) * smoothstep(1.0, 0.84, x);
        float2 y = waveStereo(wave, x) * amplitude * hold;
        if (i > -reach) {
            float2 a = float2((x - step) * u.aspect, 0.0), b = float2(x * u.aspect, 0.0);
            nearest.x = min(nearest.x, segmentDistance(p, a + float2(0.0, previous.x), b + float2(0.0, y.x)));
            nearest.y = min(nearest.y, segmentDistance(p, a + float2(0.0, previous.y), b + float2(0.0, y.y)));
        }
        previous = y;
    }

    float hold = smoothstep(0.0, 0.16, uv.x) * smoothstep(1.0, 0.84, uv.x);
    float2 here = waveStereo(wave, uv.x) * amplitude * hold;
    float3 color = u.palette[0].rgb * 0.06;

    // Each strand swings a little less than the last and trails behind it, until they
    // cross over and swing the other way.
    const int strands = 7;
    bool inReach = abs(p.y) < amplitude * hold * 1.05 + 0.04;
    for (int k = 0; k < strands && inReach; ++k) {
        float f = (float(k) + 0.5) / float(strands);
        float swing = mix(1.05, -0.60, f) * amplitude * hold;
        float x = uv.x + (f - 0.5) * 0.10 + 0.012 * sin(u.time * 0.5 + f * 6.0);
        const float e = 0.004;
        float y = slowWave(wave, x) * swing;
        float slope = (slowWave(wave, x + e) * swing - y) / (e * u.aspect);
        float d = abs(p.y - y) / sqrt(1.0 + slope * slope);
        float3 tint = paletteColor(0.20 + f * 0.34, u);
        color += tint * (exp(-d / (pixel * 1.3)) * 0.42 + exp(-d / 0.010) * 0.075) * (0.35 + light * 0.9);
    }

    for (int channel = 0; channel < 2; ++channel) {
        float d = channel == 0 ? nearest.x : nearest.y;
        float y = channel == 0 ? here.x : here.y;
        float3 tint = paletteColor((channel == 0 ? 0.24 : 0.46) + uv.x * 0.10, u);
        float core = smoothstep(width + pixel, max(0.0, width - pixel), d);
        float halo = width / (d + width);
        color += tint * (core * 1.05 + halo * halo * 0.40);

        // Light hanging between the string and its resting line.
        float inside = smoothstep(0.0, 0.012, p.y * sign(y)) * smoothstep(abs(y) + pixel, abs(y) - pixel, abs(p.y));
        float climb = saturate(abs(p.y) / 0.16);
        color += tint * inside * climb * climb * 0.16 * (0.3 + light);
    }

    float haze = spectrumSmooth(spectrum, uv.x, 0.03);
    color += paletteColor(0.30 + uv.x * 0.2, u) * haze * haze * 0.10 * exp(-abs(p.y) * 7.0);
    color *= 1.0 - 0.35 * smoothstep(0.45, 1.05, length(centred(uv, u)));
    return float4(color, 1.0);
}

// ================================================================= 4. HORIZON
// Driving into a sunset. The music leaves the horizon as light and rushes under you.
fragment float4 grid_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    float2 uv = in.uv;
    float2 p = centred(uv, u);
    const float horizon = 0.40;
    const float2 sunCentre = float2(0.0, 0.135);
    const float sunRadius = 0.205;
    float pixel = 1.0 / u.resolution.y;
    float above = uv.y - horizon;
    float3 sunLow = paletteColor(0.25, u), sunHigh = paletteColor(0.47, u);
    float3 color;

    if (above < 0.0) {
        // Perspective projection of a ground plane.
        float depth = max(-above, 1e-4);
        float z = 0.16 / depth;
        float x = p.x * z;
        float zPerPixel = z / depth * pixel;
        float xPerPixel = z * pixel + abs(p.x) * zPerPixel;

        float size = u.resolution.y / 720.0;
        float lineWidth = size * (0.8 + depth * 4.0);
        float rows = pixelLine(z * 1.6 + u.road, zPerPixel * 1.6, lineWidth);
        float columns = pixelLine(x * 1.6 + 0.5, xPerPixel * 1.6, lineWidth);

        // Distance is time: the far edge shows the sound playing now, and it reaches
        // the viewer about a second later. Bass down the middle, treble at the sides.
        float age = saturate((3.4 - z) / 3.0);
        float seconds = age * 1.1;
        float rowCount = float(history.get_height());
        float2 heard = history.sample(historySampler,
            float2(saturate(0.05 + abs(x) * 0.17), u.spectrogramCursor - seconds * 60.0 / rowCount)).rg;
        float pulse = (heard.x + heard.y) * 0.5;
        pulse *= pulse;

        float3 tint = mix(sunLow, sunHigh, saturate(pulse * 0.8 + depth * 0.6));
        float fade = smoothstep(0.0, 0.07, depth);
        color = u.palette[0].rgb * (0.10 + 0.10 * depth);
        float lines = max(rows, columns);
        color += tint * lines * (0.24 + pulse * 1.7) * fade;
        // Light spills off the lines onto the ground as the sound passes over it.
        float2 cell = abs(fract(float2(x * 1.6 + 0.5, z * 1.6 + u.road) + 0.5) - 0.5);
        float spill = exp(-min(cell.x, cell.y) * 9.0) * smoothstep(0.5, 0.05, zPerPixel * 1.6);
        color += tint * (spill * (0.03 + pulse * 0.42) + pulse * 0.10) * fade;

        // The sun's reflection, broken up by the ground.
        float shimmer = 0.55 + 0.45 * sin(z * 34.0 + u.travel * 6.0);
        float path = exp(-pow(abs(p.x) / (sunRadius * (0.75 + depth * 0.9)), 2.0));
        color += sunLow * path * shimmer * exp(-depth * 5.5) * (0.30 + u.bass * 0.30);
    } else {
        // Sky: dark overhead, warm where it meets the ground.
        color = mix(u.palette[0].rgb * 0.75, u.palette[0].rgb * 0.12, smoothstep(0.0, 0.5, above));
        color += sunLow * exp(-above * 7.0) * (0.16 + u.level * 0.12);
        // Long thin clouds, lit from below by the sun.
        float cloud = fbm(float2(p.x * 1.6 + u.time * 0.012, above * 15.0), 4);
        cloud = smoothstep(0.50, 0.80, cloud) * smoothstep(0.02, 0.10, above) * smoothstep(0.46, 0.14, above);
        color += mix(sunLow, sunHigh, 0.25) * cloud * (0.16 + 0.30 * exp(-length(float2(p.x, above) - sunCentre) * 3.0));
        color += float3(0.85, 0.90, 1.0) * starField(p + 3.0, u.time) * 0.6 * smoothstep(0.12, 0.45, above);

        float2 fromSun = float2(p.x, above) - sunCentre;
        float r = length(fromSun);
        float radius = sunRadius + u.bass * 0.012;
        float rise = saturate((fromSun.y + radius) / (2.0 * radius));
        // Slits that widen toward the bottom.
        float slit = fract(rise * 11.0 + u.time * 0.10);
        float open = smoothstep(0.72, 0.0, rise) * 0.66;
        float edge = 11.0 / (2.0 * radius) * pixel;
        float slats = smoothstep(open - edge, open + edge, slit);
        float disc = smoothstep(radius + pixel, radius - pixel, r) * slats;
        color = mix(color, mix(sunLow, sunHigh, rise * rise) * (0.70 + u.level * 0.15), disc);
        color += sunLow * exp(-max(0.0, r - radius) * 9.0) * (1.0 - disc) * (0.13 + u.beat * 0.16);

        // Two mountain ranges whose peaks swell with the music, left and right channel.
        for (int layer = 0; layer < 2; ++layer) {
            float near = float(layer);
            float x = p.x * mix(3.2, 2.1, near) + near * 17.0;
            float side = smoothstep(0.10, 0.62, abs(p.x));
            float2 lr = spectrumStereo(spectrum, saturate(0.10 + abs(p.x) * mix(0.85, 0.62, near)));
            float band = p.x < 0.0 ? lr.x : lr.y;
            float shape = fbm(float2(x * 1.7, 4.0 + near * 9.0), 5);
            float crest = side * shape * mix(0.24, 0.17, near) * (0.55 + band * 0.75);
            float d = above - crest;
            float body = smoothstep(pixel, -pixel, d);
            float3 rock = u.palette[0].rgb * mix(0.34, 0.12, near)
                        + mix(sunLow, sunHigh, 0.35) * exp(d * 26.0) * band * 0.16;
            color = mix(color, rock, body);
            color += mix(sunLow, sunHigh, near * 0.6) * exp(-abs(d) / (pixel * 1.6)) * side * (0.18 + band * 0.75);
        }
    }

    color += sunLow * exp(-abs(above) * 90.0) * (0.25 + u.level * 0.35);
    color *= 1.0 - 0.40 * smoothstep(0.50, 1.05, length(p));
    return float4(color, 1.0);
}

// =============================================================== 5. WATERFALL
// Everything you just heard, sliding left: low notes at the bottom, high at the top.
// Lit from one side like a relief map, so notes stand up off the surface.
fragment float4 spectrogram_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    float2 uv = in.uv;
    const float now = 0.88;                     // history to the left, the live edge to the right
    float2 texel = 1.0 / float2(128.0, history.get_height());       // one band, one row
    float3 color = u.palette[0].rgb * 0.10;

    if (uv.x < now) {
        float age = 1.0 - uv.x / now;
        float row = u.spectrogramCursor - age * 0.985;
        // Never past the newest row: the texture wraps, so that would be the oldest sound.
        float ahead = age * 0.985 / texel.y;
        #define HEARD(dx, dy) dot(history.sample(historySampler, float2(uv.y + (dx) * texel.x, row + min(float(dy), ahead) * texel.y)).rg, float2(0.5))
        // Sound starts and stops in an instant, which drawn literally is a wall of blocks.
        // Reading a tenth of a second either side lets notes swell and fade into each other.
        #define SOFT(dx) (HEARD(dx, 0.0) * 0.28 + (HEARD(dx, 3.0) + HEARD(dx, -3.0)) * 0.22 \
                        + (HEARD(dx, 6.5) + HEARD(dx, -6.5)) * 0.14)
        float value = SOFT(0.0);
        // The wide, soft surroundings: the glow each note throws on the space around it.
        float around = (HEARD(5.0, 4.0) + HEARD(-5.0, 4.0) + HEARD(5.0, -6.0) + HEARD(-5.0, -6.0)
                      + SOFT(10.0) + SOFT(-10.0)) / 6.0;
        #undef SOFT
        #undef HEARD

        // Pitch picks the color. Loudness alone can't pick the brightness: in a crowded mix
        // everything is loud, and it would all burn out to white. So loudness sets a base
        // that stays clear of the top, and standing out from its neighbours does the rest.
        float3 tone = paletteColor(0.20 + uv.y * 0.36, u);
        float detail = value - around;
        float base = pow(smoothstep(0.03, 1.25, value), 1.15);
        float note = smoothstep(-0.02, 0.26, detail) * smoothstep(0.10, 0.55, value);
        color += tone * around * 0.10;
        color += tone * base * (0.80 + clamp(detail * 2.2, -0.45, 0.55));
        color += mix(tone, u.palette[3].rgb, 0.35) * note * 0.50;
        // Older sound cools and sinks into the dark.
        color *= smoothstep(0.0, 0.22, uv.x) * mix(1.0, 0.42, age);
    } else {
        // The live edge: this instant's spectrum standing on its side.
        const float e = 0.004;
        float value = saturate(spectrumSmooth(spectrum, uv.y, 0.009));
        float slope = (spectrumSmooth(spectrum, uv.y + e, 0.009) - spectrumSmooth(spectrum, uv.y - e, 0.009)) / (2.0 * e);
        float x = (uv.x - now) / (1.0 - now);
        float pixel = 1.0 / (u.resolution.x * (1.0 - now));
        float length = value * 0.90;
        // Distance to the outline itself, so it keeps one thickness on slopes and level runs.
        slope *= 0.90 * (1.0 - now) * u.aspect;
        float away = abs(x - length) / sqrt(1.0 + slope * slope);
        float3 tint = paletteColor(0.20 + uv.y * 0.36, u);
        color += tint * smoothstep(length + pixel, length - pixel, x) * (0.10 + 0.55 * saturate(x / max(length, 0.01)));
        color += mix(tint, float3(1.0), 0.3) * exp(-away / (pixel * 2.2)) * (0.25 + value);
    }

    color += mix(paletteColor(0.20 + uv.y * 0.36, u), float3(1.0), 0.3) * exp(-abs(uv.x - now) * u.resolution.x / 1.6)
           * (0.35 + u.level * 0.5 + u.beat * 0.4);
    return float4(color, 1.0);
}

// ============================================================= 6. VECTORSCOPE
// The left channel plotted against the right, inside a ring showing the spectrum.
fragment float4 vectorscope_fragment(VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> spectrum [[texture(0)]],
        texture2d<float> wave [[texture(1)]],
        texture2d<float> history [[texture(2)]]) {
    float2 p = centred(in.uv, u);
    float r = length(p);
    float pixel = 1.0 / u.resolution.y;
    float3 color = u.palette[0].rgb * 0.06;
    // A lens inside the ring: faint light pooling at its edge, swelling with the level.
    const float ring = 0.385;
    float lens = smoothstep(ring, ring - 0.012, r);
    color += paletteColor(0.26, u) * lens * (pow(r / ring, 5.0) * (0.05 + u.level * 0.13) + 0.012);
    // And its glow on the dark outside, brightest beside the loudest notes.
    float2 beside = spectrumStereo(spectrum, 0.02 + 0.94 * acos(clamp(-p.y / max(r, 1e-4), -1.0, 1.0)) / M_PI_F);
    float lit = (beside.x + beside.y) * 0.5;
    color += paletteColor(0.34, u) * (1.0 - lens) * lit * lit * exp(-(r - ring) * 7.0) * 0.20;

    // A soft glow fills the wedge the sound occupies; it opens as the mix widens.
    float angle = abs(atan2(p.x, abs(p.y) + 1e-4));
    float spread = 0.22 + u.stereoWidth * 0.80;
    color += paletteColor(0.30, u) * smoothstep(spread + 0.35, spread - 0.25, angle)
           * exp(-r * 5.0) * (0.03 + u.level * 0.12);

    // Spectrum ring: bass at the bottom, treble at the top, each channel on its side.
    const float spokes = 84.0;
    float turn = acos(clamp(-p.y / max(r, 1e-4), -1.0, 1.0)) / M_PI_F;      // 0 bottom ... 1 top
    float slot = turn * spokes;
    float centre = (floor(slot) + 0.5) / spokes;
    float2 lr = spectrumStereo(spectrum, 0.02 + centre * 0.94);
    float side = smoothstep(0.0, 0.10, min(centre, 1.0 - centre)) * 0.5 + 0.5;
    float value = p.x < 0.0 ? mix(lr.y, lr.x, side) : mix(lr.x, lr.y, side);
    float outer = ring + 0.005 + saturate(value) * 0.100;
    float gap = abs(fract(slot) - 0.5) * M_PI_F * r / spokes;               // distance off the spoke
    float spoke = smoothstep(0.0036 + pixel, 0.0036 - pixel, gap)
                * smoothstep(ring - pixel, ring + pixel, r) * smoothstep(outer + pixel, outer - pixel, r);
    color += paletteColor(0.24 + centre * 0.36, u) * spoke * (0.25 + value * 1.05) * mix(0.55, 1.15, saturate((r - ring) / 0.07));
    color += paletteColor(0.45, u) * exp(-abs(r - ring + 0.008) / (pixel * 1.2)) * (0.16 + u.beat * 0.35);
    return float4(color, 1.0);
}

struct TraceOut {
    float4 position [[position]];
    float2 local;                   // along and across the segment, in pixels
    float reach [[flat]];
    float radius [[flat]];
    float3 color;
};

/// Where the beam is at time `t`. The wave is rounded off first: every last hiss of
/// treble turns the figure into a knot, while the slower part draws clean loops.
static inline float2 scopePoint(texture2d<float> wave, float t) {
    const float s = 2.0 / 512.0;
    float2 lr = waveStereo(wave, t) * 0.24;
    const float weights[4] = { 0.19, 0.11, 0.055, 0.025 };
    for (int i = 0; i < 4; ++i) {
        float offset = s * float(i + 1);
        lr += (waveStereo(wave, t - offset) + waveStereo(wave, t + offset)) * weights[i];
    }
    // Mid/side axes, as on a hardware scope: mono is a vertical line. The sideways
    // part is exaggerated, because most mixes are close enough to mono to look thin.
    float2 q = float2((lr.x - lr.y) * 2.4, lr.x + lr.y) * 0.70710678 * 0.46;
    // Ease big swings back inside the ring.
    float far = length(q);
    return q * (0.350 * tanh(far / 0.350) / max(far, 1e-5));
}

/// One quad per pair of neighbouring samples, so the trace is a line at any speed
/// instead of a scatter of dots.
vertex TraceOut stereo_trace_vertex(uint vid [[vertex_id]], uint id [[instance_id]],
                                    constant Uniforms &u [[buffer(0)]],
                                    texture2d<float> wave [[texture(1)]]) {
    const float count = 1536.0;                 // must match Renderer.traceSegments
    float2 ends[2];
    float t = 0.0;
    for (int i = 0; i < 2; ++i) {
        t = (float(id) + float(i) + 0.5) / (count + 1.0);
        ends[i] = scopePoint(wave, t);
    }
    float scale = u.resolution.y;
    float2 a = ends[0] * scale, b = ends[1] * scale;
    float2 along = b - a;
    float span = length(along);
    along = span > 1e-3 ? along / span : float2(1.0, 0.0);
    float2 normal = float2(-along.y, along.x);
    float radius = max(1.4, scale * 0.0026);

    float2 corner = float2(vid & 1 ? 1.0 : -1.0, vid & 2 ? 1.0 : -1.0);
    TraceOut out;
    out.local = float2(corner.x * (span * 0.5 + 1.0), corner.y * radius);
    out.reach = span * 0.5;
    out.radius = radius;
    float2 point = (a + b) * 0.5 + along * out.local.x + normal * out.local.y;
    out.position = float4(point / (u.resolution * 0.5), 0.0, 1.0);

    // A beam that moves faster leaves less light behind.
    float dwell = clamp(scale * 0.0110 / (span + scale * 0.0020), 0.30, 3.2);
    float fade = smoothstep(0.0, 0.08, t) * smoothstep(1.0, 0.96, t);
    float3 tint = paletteColor(0.24 + t * 0.30, u);
    out.color = tint * dwell * fade * (0.42 + u.level * 0.35 + u.beat * 0.25);
    return out;
}

fragment float4 stereo_trace_fragment(TraceOut in [[stage_in]]) {
    // Neighbouring segments share their ends: each fades out over the same pixel the
    // next fades in, so joints are no brighter than the line between them.
    float ends = saturate(in.reach + 0.5 - abs(in.local.x));
    float falloff = saturate(1.0 - abs(in.local.y) / in.radius);
    return float4(in.color * ends * falloff, 1.0);
}

// ==================================================================== 7. FLOW
// Backdrop for the particle simulation: a faint current the motes swim through.
fragment float4 flow_fragment(VertexOut in [[stage_in]],
                              constant Uniforms &u [[buffer(0)]],
                              texture2d<float> spectrum [[texture(0)]],
                              texture2d<float> wave [[texture(1)]],
                              texture2d<float> history [[texture(2)]]) {
    float2 p = centred(in.uv, u);
    float haze = fbm(p * 1.8 + float2(u.time * 0.02, -u.time * 0.03), 4);
    float deep = fbm(p * 1.1 + float2(-u.time * 0.015, 8.0) + haze * 0.8, 3);
    float3 color = u.palette[0].rgb * (0.08 + 0.22 * haze);
    // Two slow clouds of light, one for the low notes and one for the high.
    color += paletteColor(0.24, u) * smoothstep(0.42, 0.85, haze) * (0.05 + u.bass * 0.22);
    color += paletteColor(0.52, u) * smoothstep(0.42, 0.85, deep) * (0.03 + u.treble * 0.20);
    color += paletteColor(0.55, u) * exp(-length(p) * 5.0) * u.beat * 0.07;
    color *= 1.0 - 0.5 * smoothstep(0.40, 1.05, length(p));
    return float4(color, 1.0);
}

struct Particle {
    float2 position;    // centred, aspect-corrected: y in -0.5...0.5
    float2 velocity;
    float life;         // seconds left
    float span;         // seconds it was born with
    float band;         // which slice of the spectrum drives it
    float energy;       // smoothed level of that slice
};

static inline float flowPotential(float2 p, float t) {
    return valueNoise(p + float2(t, -t * 0.7)) + 0.5 * valueNoise(p * 2.1 + float2(-t * 1.3, t) + 19.0);
}

/// Where a mote sits in the field. The kernel and the vertex stage must agree.
static inline float2 flowPoint(float2 position, float band) { return position * 1.9 + band * 1.1; }
static inline float flowTime(constant Uniforms &u) { return u.time * 0.07 + u.travel * 0.03; }

kernel void flow_update(device Particle *particles [[buffer(1)]],
                        constant Uniforms &u [[buffer(0)]],
                        texture2d<float> spectrum [[texture(0)]],
                        uint id [[thread_position_in_grid]]) {
    Particle q = particles[id];
    float dt = min(u.dt, 1.0 / 30.0);
    q.life -= dt;

    float2 limit = float2(u.aspect * 0.5, 0.5) + 0.06;
    if (q.life <= 0.0 || any(abs(q.position) > limit)) {
        float2 seed = float2(float(id % 4096u), float(id / 4096u)) + fract(u.time * 0.37) * 61.0;
        float2 a = hash22(seed + 1.7);
        float2 b = hash22(seed + 47.3);
        q.position = (a - 0.5) * float2(u.aspect, 1.0) * 1.04;
        q.velocity = float2(0.0);
        q.span = 1.6 + b.x * 4.0;
        // A freshly zeroed buffer spawns everything at once; stagger the first deaths.
        q.life = q.span * (q.band == 0.0 ? hash21(seed + 9.1) : 1.0);
        q.band = 0.02 + 0.93 * b.y;
        q.energy = 0.0;
    }

    float target = spectrumAt(spectrum, q.band);
    q.energy += (target - q.energy) * (1.0 - exp(-dt * (target > q.energy ? 26.0 : 5.0)));

    // The curl of a noise field has no sources or sinks, so motes stream and eddy
    // like a fluid instead of piling up. Bands sit at different depths in the field.
    float2 s = flowPoint(q.position, q.band);
    float t = flowTime(u);
    const float e = 0.02;
    float dx = flowPotential(s + float2(e, 0.0), t) - flowPotential(s - float2(e, 0.0), t);
    float dy = flowPotential(s + float2(0.0, e), t) - flowPotential(s - float2(0.0, e), t);
    float2 curl = float2(dy, -dx) / (2.0 * e);

    float r = length(q.position) + 1e-3;
    float2 outward = q.position / r;
    float2 wanted = curl * (0.045 + q.energy * 0.26 + u.bass * 0.07);
    wanted += float2(-outward.y, outward.x) * (0.012 + u.mid * 0.05) * smoothstep(0.0, 0.25, r);
    wanted += outward * u.beat * 0.34 * exp(-r * 2.6);

    q.velocity += (wanted - q.velocity) * (1.0 - exp(-dt * 6.0));
    q.position += q.velocity * dt;
    particles[id] = q;
}

struct FlowOut {
    float4 position [[position]];
    float2 local;                   // along and across the streak, in pixels
    float reach [[flat]];
    float radius [[flat]];
    float3 color [[flat]];
};

/// Each mote is a short streak lying along its own path, long enough to bridge the
/// distance to where it was last frame. Round dots left dotted lines behind them.
vertex FlowOut flow_vertex(uint vid [[vertex_id]], uint id [[instance_id]],
                           const device Particle *particles [[buffer(1)]],
                           constant Uniforms &u [[buffer(0)]]) {
    Particle q = particles[id];
    float age = q.span - q.life;
    float fade = smoothstep(0.0, 0.35, age) * smoothstep(0.0, 0.6, q.life);
    float speed = length(q.velocity);
    float heat = saturate(speed * 2.6);
    float scale = u.resolution.y;

    // Most motes are dust; a few float close to the viewer, large and out of focus.
    float close = step(0.985, hash21(float2(float(id & 1023u), float(id >> 10))));
    float size = scale * (0.00085 + 0.00085 * q.energy) * (1.0 + close * 3.2);   // radius in pixels
    float radius = max(0.9, size);
    float reach = speed * (min(u.dt, 1.0 / 30.0) + 0.012) * 0.5 * scale;
    float2 along = speed > 1e-4 ? q.velocity / speed : float2(1.0, 0.0);
    float2 corner = float2(vid & 1 ? 1.0 : -1.0, vid & 2 ? 1.0 : -1.0);

    FlowOut out;
    out.local = float2(corner.x * (reach + radius), corner.y * radius);
    out.reach = reach;
    out.radius = radius;
    float2 point = q.position * scale - along * reach
                 + along * out.local.x + float2(-along.y, along.x) * out.local.y;
    out.position = float4(point / (u.resolution * 0.5), 0.0, 1.0);

    // Streaks can't get thinner than a pixel, so at low resolutions dim them instead.
    float coverage = min(1.0, size / radius);
    float3 tint = mix(paletteColor(0.18 + q.band * 0.34, u), float3(1.0), heat * heat * 0.10);
    // Motes travel along contours of the potential, so lighting some contours more than
    // others draws them out into silky filaments with dark water between.
    float contour = abs(fract(flowPotential(flowPoint(q.position, q.band), flowTime(u)) * 3.0) - 0.5) * 2.0;
    float filament = 0.045 + 2.5 * pow(contour, 5.0);
    filament = mix(filament, 0.30, close);
    // The same light spread along a longer streak is dimmer.
    float spreadOut = radius / (radius + reach * 0.45);
    out.color = tint * fade * coverage * filament * spreadOut
              * (0.13 + q.energy * 0.45 + q.energy * q.energy * 0.85 + heat * 0.60 + u.beat * 0.16);
    return out;
}

fragment float4 flow_streak_fragment(FlowOut in [[stage_in]]) {
    float2 q = float2(max(abs(in.local.x) - in.reach, 0.0), in.local.y);
    return float4(in.color * smoothstep(1.0, 0.15, length(q) / in.radius), 1.0);
}

// ================================================================== 8. RIDGES
// The last few seconds as a mountain range: each ridge is one instant's spectrum,
// born at the front and carried back. Left channel left of centre, right to the right.
fragment float4 ridges_fragment(VertexOut in [[stage_in]],
                                constant Uniforms &u [[buffer(0)]],
                                texture2d<float> spectrum [[texture(0)]],
                                texture2d<float> wave [[texture(1)]],
                                texture2d<float> history [[texture(2)]]) {
    const int ridgeCount = 40;
    const float rowsPerRidge = 8.0;             // must divide the row count evenly
    float rowCount = float(history.get_height());
    float2 uv = in.uv;
    float x = (uv.x - 0.5) * 2.0;

    // The ground is the same dark as the ridges' own flanks, so their ends melt into it.
    float sky = smoothstep(0.72, 0.80, uv.y);
    float3 color = u.palette[0].rgb * mix(0.07, 0.34, sky * smoothstep(0.6, 1.0, uv.y));
    color += sky * paletteColor(0.30, u) * exp(-abs(uv.y - 0.78) * 9.0) * exp(-x * x * 2.0)
           * (0.08 + u.bass * 0.22 + u.beat * 0.12);
    color += float3(0.80, 0.87, 1.0) * starField(centred(uv, u) + 11.0, u.time) * 0.5 * smoothstep(0.74, 0.95, uv.y);

    // Ridges are pinned to the instant they were captured, so they glide backwards
    // smoothly; only their depth changes.
    float phase = fract(u.spectrogramCursor * rowCount / rowsPerRidge);
    float pixel = 1.0 / u.resolution.y;

    // Front to back: the first ridge that covers this pixel hides everything behind it.
    for (int i = 0; i < ridgeCount; ++i) {
        float order = float(i) + phase;
        float a = order / float(ridgeCount);
        float base = 0.07 + 0.70 * (1.0 - exp(-a * 1.7)) / (1.0 - exp(-1.7));
        float across = x / mix(0.98, 0.60, a);
        // Rounded off at zero: the sides mirror each other, and would meet in a sharp crease.
        const float crease = 0.045;
        float bend = sqrt(across * across + crease * crease);
        float reach = bend - crease;
        if (reach > 1.0) { continue; }

        float height = mix(0.31, 0.13, a);
        // Well above anything this ridge could reach, halo included.
        if (uv.y > base + height + 0.04) { continue; }

        float row = u.spectrogramCursor - order * rowsPerRidge / rowCount;
        float envelope = 1.0 - smoothstep(0.62, 1.0, reach);
        const float e = 0.004;
        float2 here = history.sample(historySampler, float2(reach * 0.92, row)).rg;
        float2 next = history.sample(historySampler, float2((reach + e) * 0.92, row)).rg;
        // Meet at the average in the middle so the two channels join without a step.
        float side = 0.5 + 0.5 * smoothstep(0.0, 0.10, reach);
        float v0 = across < 0.0 ? mix(here.y, here.x, side) : mix(here.x, here.y, side);
        float v1 = across < 0.0 ? mix(next.y, next.x, side) : mix(next.x, next.y, side);
        v0 = v0 * sqrt(max(v0, 0.0)) * envelope * height;
        v1 = v1 * sqrt(max(v1, 0.0)) * envelope * height;

        float crest = base + v0;
        float slope = (v1 - v0) / (e * mix(0.98, 0.60, a) * 0.5 * u.aspect) * abs(across) / bend;
        float drop = uv.y - crest;
        float distance = drop / sqrt(1.0 + slope * slope);
        // New ridges fade in at the front, old ones into the distance.
        float presence = smoothstep(0.0, 1.0, order) * (1.0 - a * a) * smoothstep(1.0, 0.72, reach);
        float lift = saturate(v0 / height);

        // Valleys take one color and peaks another, so height reads at a glance.
        float3 tint = paletteColor(0.21 + smoothstep(0.05, 0.80, lift) * 0.24, u);
        float width = max(1.0, u.resolution.y / 720.0 * mix(1.25, 0.8, a)) * pixel;
        float line = smoothstep(width + pixel, max(0.0, width - pixel), abs(distance));
        // Under a steep face the slope-corrected distance stays small a long way down;
        // the plain vertical one stops the halo from streaking.
        float halo = exp(-abs(distance) / (pixel * 7.0) - abs(drop) * 45.0) * 0.22;
        float3 ink = tint * (line * (0.42 + lift * 1.15) + halo * (0.25 + lift * 1.0)) * presence;

        if (distance < 0.0) {
            // Slopes catch the light near the crest and on the side facing the middle.
            float facing = 0.6 + 0.4 * saturate(-slope * 0.35);
            float3 body = u.palette[0].rgb * 0.07
                        + tint * lift * exp(drop * 11.0) * facing * (0.34 + u.beat * 0.16) * presence;
            // While a new ridge fades in, let what's behind it show through.
            // The far ends dissolve too, rather than stopping at a stepped edge.
            float solid = smoothstep(0.0, 1.0, order) * smoothstep(1.0, 0.80, reach) * smoothstep(1.0, 0.88, a);
            color = mix(color, body, solid) + ink;
            if (solid > 0.999) { break; }
        } else {
            color += ink;
        }
    }

    color *= 1.0 - 0.35 * smoothstep(0.55, 1.1, length(centred(uv, u)));
    return float4(color, 1.0);
}

// ================================================================= composite
// Must match CompositeUniforms in Renderer.swift (8 floats).
struct CompositeUniforms {
    float decay;        // share of the previous frame kept, already scaled to dt
    float zoom;         // how far the history grows this frame, likewise
    float edrScale;
    float time;
    float grain;
    float transition;   // 0 = outgoing scene only, 1 = incoming scene only
    float glow;
    float pad;
};

fragment float4 trail_fragment(VertexOut in [[stage_in]],
                               constant CompositeUniforms &c [[buffer(0)]],
                               texture2d<float> scene [[texture(0)]],
                               texture2d<float> history [[texture(1)]],
                               texture2d<float> outgoing [[texture(2)]]) {
    float2 flipped = float2(in.uv.x, 1.0 - in.uv.y);
    float3 incoming = scene.sample(linearSampler, flipped).rgb;
    float3 leaving = outgoing.sample(linearSampler, flipped).rgb;
    float3 current = mix(leaving, incoming, c.transition);
    // Zoom the history a hair so trails bloom outward instead of smearing in place.
    float2 warped = (in.uv - 0.5) * (1.0 - c.zoom) + 0.5;
    float3 previous = history.sample(linearSampler, float2(warped.x, 1.0 - warped.y)).rgb;
    return float4(max(current, previous * c.decay), 1.0);
}

/// Carries the trails across a change of render size.
fragment float4 copy_fragment(VertexOut in [[stage_in]], texture2d<float> source [[texture(0)]]) {
    return float4(source.sample(linearSampler, float2(in.uv.x, 1.0 - in.uv.y)).rgb, 1.0);
}

/// Hue-preserving tone map.
///
/// Running ACES per channel pulls every bright pixel toward white, which is death
/// for neon. Tone-map the peak channel instead and keep the colour ratio, then
/// whiten only where the result is genuinely near clipping.
static inline float3 tonemap(float3 color) {
    float peak = max(max(color.r, color.g), color.b);
    if (peak < 1e-5) return color;
    const float a = 2.51, b = 0.03, c = 2.43, d = 0.59, e = 0.14;
    float mapped = saturate((peak * (a * peak + b)) / (peak * (c * peak + d) + e));
    float3 ratio = color / peak;
    ratio = mix(ratio, float3(1.0), pow(mapped, 5.0) * 0.4);
    return ratio * mapped;
}

// Glow: shrink the picture repeatedly, then add each size back into the one above. The
// alpha channel carries how bright the picture will look on screen, for the flash limiter.
fragment float4 bloom_down_fragment(VertexOut in [[stage_in]],
                                    constant float &threshold [[buffer(0)]],
                                    texture2d<float> source [[texture(0)]]) {
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float2 texel = 1.0 / float2(source.get_width(), source.get_height());
    float3 sum = source.sample(linearSampler, uv).rgb * 4.0;
    sum += source.sample(linearSampler, uv + texel * float2(-1.0, -1.0)).rgb;
    sum += source.sample(linearSampler, uv + texel * float2( 1.0, -1.0)).rgb;
    sum += source.sample(linearSampler, uv + texel * float2(-1.0,  1.0)).rgb;
    sum += source.sample(linearSampler, uv + texel * float2( 1.0,  1.0)).rgb;
    sum /= 8.0;
    float light = source.sample(linearSampler, uv).a;
    if (threshold > 0.0) {
        light = dot(pow(tonemap(sum), float3(2.2)), float3(0.2126, 0.7152, 0.0722));
        // Only light sources glow; letting midtones through just fogs the picture.
        float peak = max(max(sum.r, sum.g), sum.b);
        sum *= smoothstep(threshold * 0.5, threshold * 2.0, peak);
        sum /= 1.0 + max(0.0, peak - 2.0) * 0.5;       // tame single-pixel fireflies
    }
    return float4(sum, light);
}

/// Flash limiter. Keeps a slow running average of the picture's brightness, and works out
/// how far to hold the current frame back toward it. It watches the finished picture, so
/// it catches a sudden change whatever caused it, and leaves movement and shape alone.
/// One pixel: .r is the running average, .g the correction.
fragment float4 limiter_fragment(VertexOut in [[stage_in]],
                                 constant float &weight [[buffer(0)]],
                                 texture2d<float> glow [[texture(0)]],
                                 texture2d<float> previous [[texture(1)]]) {
    float now = 0.0;
    for (int y = 0; y < 18; ++y) {
        for (int x = 0; x < 32; ++x) {
            now += glow.sample(linearSampler, (float2(x, y) + 0.5) / float2(32.0, 18.0)).a;
        }
    }
    now = now / 576.0 + 0.002;
    float usual = mix(previous.read(uint2(0)).r, now, weight);
    return float4(usual, clamp(pow(usual / now, 0.75), 0.45, 1.30), 0.0, 1.0);
}

fragment float4 bloom_up_fragment(VertexOut in [[stage_in]], texture2d<float> source [[texture(0)]]) {
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float2 texel = 1.0 / float2(source.get_width(), source.get_height());
    float3 sum = source.sample(linearSampler, uv).rgb * 4.0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) { continue; }
            float weight = (x == 0 || y == 0) ? 2.0 : 1.0;
            sum += source.sample(linearSampler, uv + texel * float2(float(x), float(y))).rgb * weight;
        }
    }
    return float4(sum / 16.0, 1.0);
}

fragment float4 present_fragment(VertexOut in [[stage_in]],
                                 constant CompositeUniforms &c [[buffer(0)]],
                                 texture2d<float> scene [[texture(0)]],
                                 texture2d<float> bloom [[texture(1)]],
                                 texture2d<float> limiter [[texture(2)]]) {
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float3 color = scene.sample(linearSampler, uv).rgb;
    if (c.glow > 0.001) { color += bloom.sample(linearSampler, uv).rgb * c.glow; }

    color = tonemap(color * 1.08);

    // Fixed-size dither breaks up banding in the big smooth gradients.
    float grain = (hash21(in.uv * 1024.0 + fract(c.time) * 37.0) - 0.5) * c.grain;
    color = saturate(color + grain);

    // The framebuffer is extended-linear, so undo sRGB. Only the brightest parts are
    // pushed into the display's headroom: scaling everything would just be a
    // brightness knob, while this keeps the picture and lets the lights be lights.
    float3 linearColor = pow(color, float3(2.2)) * limiter.read(uint2(0)).g;
    float peak = max(max(color.r, color.g), color.b);
    float highlight = smoothstep(0.62, 1.0, peak);
    return float4(linearColor * mix(1.0, c.edrScale, highlight * highlight), 1.0);
}
