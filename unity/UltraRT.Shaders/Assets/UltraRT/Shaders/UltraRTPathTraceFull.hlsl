#ifndef ULTRART_PATHTRACE_FULL_INCLUDED
#define ULTRART_PATHTRACE_FULL_INCLUDED

// The `pathtrace` view mode (docs/path-tracing.md): multi-bounce paths with next-event estimation at every vertex.
// Included by PathTrace.raytrace, whose RayGenPT entry point runs the same primary-hit code as RayGen (relight) and
// calls PtLobes where relight traces its single cache-terminated bounce and its reflection ray. The
// G-buffer is the same, so both denoiser paths (ours, DLSS RR) and every later pass read it unchanged.
//
// A path vertex:
//   emission       0 for emitters the light sampling covers (_EmissiveBounceWeight), in full after a specular bounce
//   direct light   DirectOne: fill lights + RIS over lights and emissive triangles, one shadow ray
//   sky            SkyDirect: one table sample with a visibility ray, MIS-weighted against the cosine bounce
//   next segment   the specular lobe with probability by its weight (the composite's SpecularTerms), else cosine
// The last vertex of a path takes its lighting from the radiance cache (direct + every further bounce) when the tail
// is on and its cell is valid; that is the only place the cache enters a path.
// Footprint termination (docs/path-tracing.md, "Footprint"): a vertex whose ray cone is wider there than
// _PtParams3.z cache cells is the last one, when its cell is valid. After a cosine bounce the cone opens fast, so only
// near hits (contact shadows, colour bleeding between close surfaces) trace another segment; mirrors keep theirs.
//
// Needs, from the includer: Rand, CosineHemisphere, ReflectionDirection, TraceSceneCone, DiffuseCone, GlossyCone, DirectOne, SkyDirect,
// SkyMissWeight, CacheQueryTotal, EffectsAlong, StainTint, SpecularTerms, _ReflParams, _ReflMaxRadiance, _Ambient, _BounceAmbient,
// _EmissionScale.

// x paths per pixel (1-4), y bounce rays per path (1-4), z radiance-cache tail at the last vertex (0/1),
// w Russian roulette: paths whose throughput falls below this survive in proportion (0 = off)
float4 _PtParams;
// x firefly clamp on one path's radiance (luminance, lighting units; 0 = off), y specular lobes at path vertices (0/1),
// z sky samples at path vertices (0/1; the primary hit always takes one), w light samples at the primary hit (1-4; RIS
// only, _LightSampling 1)
float4 _PtParams2;
// x water / glass / blood in the path (0/1): path rays see the transparent proxies (mask 0x10) and reflect off them by
// Fresnel or pass through tinted, y how much of the surface colour tints what passes through (0-1), z footprint termination:
// the ray cone's width at a vertex, in cache cells, from which the path ends in the cache there (0 = off)
float4 _PtParams3;

float PtLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// Radiance arriving at r.Origin from r.Direction (lighting space), following the path for up to `bounces` segments.
//   specular   the first direction came from a specular lobe: emitters count in full, a sky miss is not MIS-weighted,
//              and V1's model is seen as reflection rays see it
//   nPrev      the normal the first direction was cosine-sampled around (the sky MIS weight of a diffuse miss)
//   firstDist  path length to the first hit (through portals); 1000 for the sky
//   effectW    the weight of glowing effects on the first segment when it is specular (EffectLobeWeight of its lobe)
//   cone       ray cone at r.Origin (width, spread angle) for the hits' texture LOD (docs/materials.md, "Texture LOD")
float3 PtPath(RayDesc r, bool specular, float3 nPrev, float effectW, float2 cone, int bounces,
              uint v0Slot, uint2 v0DirectHalf, inout uint rng, out float firstDist)
{
    float3 L = 0;
    float3 T = 1;
    firstDist = 1000.0;
    bool cacheTail = _PtParams.z > 0.5;
    bool specLobes = _PtParams2.y > 0.5 && _ReflParams.x > 0.5;
    bool skyNee = _PtParams2.z > 0.5;
    bool skyMis = true; // the vertex this segment leaves took a direct sky sample (the primary hit always does)
    uint surfaces = ULTRART_MASK_SCENE | (_PtParams3.x > 0.5 ? ULTRART_MASK_TRANSPARENT : 0u);
    int crossings = 0; // transparent surfaces met so far (they don't count as bounces; at most 3 per path)
    float3 ambient = ToLight(_Ambient.rgb) * _BounceAmbient * RelightAmbientScale();
    bool recordCache = v0Slot != ULTRART_CACHE_NONE;
    uint v1Slot = ULTRART_CACHE_NONE;
    uint2 v1DirectHalf = 0;
    [loop] for (int b = 1; b <= bounces; b++)
    {
        RayPayload h;
        float travelled;
        ULTRART_SET_RAY_KIND(specular ? ULTRART_RAY_REFLECTION : ULTRART_RAY_BOUNCE);
        TraceSceneCone(RAY_FLAG_CULL_BACK_FACING_TRIANGLES,
                       surfaces | PlayerRayMask(specular ? ULTRART_PLAYER_REFLECTION : ULTRART_PLAYER_BOUNCE), cone, r, h, travelled); // r: the last segment after portals
        // Glowing effects in front of what a specular lobe sees (UltraRTEffects.hlsl). Cosine bounces get their light
        // from the effects' point lights instead.
        if (specular) L += T * ToLight(EffectsAlong(r.Origin, r.Direction, h.t < 0.0 ? 1.0e4 : h.t) * effectW);
        if (h.t < 0.0)
        {
            // Sky (sky walls report a miss too). After a cosine bounce the sky was also sampled directly at the previous
            // vertex: balance heuristic. A specular lobe sees the sky as it is drawn.
            float3 skyTerm = 0;
            if (specular) skyTerm = ToLight(SkyRadiance(r.Direction));
            else skyTerm = SkyLightRadiance(r.Direction) * (skyMis ? SkyMissWeight(nPrev, r.Direction) : 1.0);
            L += T * skyTerm;
            if (recordCache)
            {
                if (b == 1)
                {
                    float3 v0Dir = float3(f16tof32(v0DirectHalf.x), f16tof32(v0DirectHalf.x >> 16), f16tof32(v0DirectHalf.y));
                    CacheAccumulate(v0Slot, v0Dir + skyTerm, skyTerm, _CacheFold.w);
                }
                else if (b == 2 && v1Slot != ULTRART_CACHE_NONE)
                {
                    float3 v1Dir = float3(f16tof32(v1DirectHalf.x), f16tof32(v1DirectHalf.x >> 16), f16tof32(v1DirectHalf.y));
                    CacheAccumulate(v1Slot, v1Dir + skyTerm, skyTerm, _CacheFold.w);
                    v1Slot = ULTRART_CACHE_NONE;
                }
            }
            break;
        }
        float3 hp = r.Origin + r.Direction * h.t;
        float3 hn = h.normal; // faces the ray; no per-texel detail on path vertices (docs/materials.md)
        cone.x += cone.y * (travelled + h.t);
        uint transparent = (h.flags >> ULTRART_FLAG_TRANSPARENT_SHIFT) & 3u;
        if (transparent != 0u)
        {
            // Water, glass or liquid blood (the game draws it for the camera; here a path meets it): a mirror reflection
            // with the Fresnel probability, else straight through, tinted by its colour. Not a bounce. After 3 of them
            // the rest of the path ignores transparents (a ray skimming a pool could otherwise cross it for ever).
            if (++crossings >= 3) surfaces = ULTRART_MASK_SCENE;
            float f0 = FromUnorm8(h.material >> 16);
            float F = f0 + (1.0 - f0) * pow(1.0 - saturate(dot(hn, -r.Direction)), 5.0);
            if (Rand(rng) < F)
            {
                r.Origin = hp + hn * 0.02;
                r.Direction = reflect(r.Direction, hn);
                specular = true;
                effectW = 1.0;
            }
            else
            {
                r.Origin = hp + r.Direction * 0.02;
                T *= lerp(1.0, ToLight(h.albedo), _PtParams3.y * (transparent == 3u ? 1.0 : 0.6));
            }
            r.TMin = 0.0;
            r.TMax = 1.0e4;
            b--;
            continue;
        }
        if (b == 1) firstDist = travelled + h.t;
        bool last = b == bounces;
        // The cache at the last vertex, and at any vertex the ray cone has outgrown (which then is the last).
        // On the 1/16 coherent cache-write warps, do not early-terminate at b == 1 so b == 2 refreshes vertex 1's cell.
        float3 light = 0;
        bool tail = false;
        bool wide = false;
        if (!recordCache || b > 1)
            wide = _PtParams3.z > 0.0 && cone.x >= _PtParams3.z * CacheCellSize(CacheLevel(hp));
        if ((last || wide) && cacheTail) tail = CacheQueryTotal(hp, hn, light); // not && (no short-circuit in HLSL 2018)
        if (tail) last = true;

        // Seen along a specular segment (a reflection): the game's blood stains, which only its camera view draws. Its
        // composite multiplies the whole pixel, so the emission takes the tint too.
        float3 stainTint = 1.0;
        if (specular) stainTint = StainTint(hp, hn); // not ?: (both sides run in HLSL 2018)

        // Emitters the light sampling covers must not count again when a cosine bounce hits them.
        float3 emTerm = ToLight(PayloadEmission(h) * StainEmissionTint(stainTint) * (_EmissionScale * (specular ? 1.0 : _EmissiveBounceWeight)));
        L += T * emTerm;

        // The surface: a diffuse part (albedo x keep) and, on glossy and REFLECTION materials, the specular lobe the
        // composite adds at primary hits. The last vertex is all diffuse: its lobe would need one more segment.
        SurfaceMaterial mat = MaterialFromPayload(h.material, h.flags);
        float3 albedo = h.albedo * stainTint;
        float3 specW = 0;
        float keep = 1.0;
        if (specLobes && !last && mat.mode != ULTRART_REFL_NONE)
            SpecularTerms(mat, albedo, saturate(dot(hn, -r.Direction)), _ReflParams.yz, specW, keep);
        float3 diffuse = ToLight(albedo * keep);
        float lit = h.alpha; // 0 = fullbright: shows its albedo whatever the light, and reflects none

        if (!tail)
        {
            uint savedPM = g_ShadowPlayerMask;
            if (recordCache) g_ShadowPlayerMask = 0u;
            light = DirectOne(hp, hn, PayloadLayer(h), rng);
            g_ShadowPlayerMask = savedPM;
            if (skyNee) light += SkyDirect(hp, hn, rng);
        }
        L += T * diffuse * lerp(1.0, light + ambient, lit);

        if (recordCache)
        {
            if (b == 1)
            {
                float3 alb1 = min(ToLight(h.albedo), _CacheFold.z);
                float3 tailVal = tail ? light * _CacheFold.y : light;
                float3 inc0 = emTerm + alb1 * lerp(1.0, tailVal, lit);
                float3 v0Dir = float3(f16tof32(v0DirectHalf.x), f16tof32(v0DirectHalf.x >> 16), f16tof32(v0DirectHalf.y));
                CacheAccumulate(v0Slot, v0Dir + inc0, inc0, _CacheFold.w);
                if (!last && !tail)
                {
                    v1Slot = CacheInsert(hp, hn);
                    v1DirectHalf = PackEmissionHalf(light);
                }
            }
            else if (b == 2 && v1Slot != ULTRART_CACHE_NONE)
            {
                float3 tailVal = tail ? light * _CacheFold.y : (_CacheFold.y > 0.0 ? light : 0.0);
                float3 alb2 = min(ToLight(h.albedo), _CacheFold.z);
                float3 inc1 = emTerm + alb2 * lerp(1.0, tailVal, lit);
                float3 v1Dir = float3(f16tof32(v1DirectHalf.x), f16tof32(v1DirectHalf.x >> 16), f16tof32(v1DirectHalf.y));
                CacheAccumulate(v1Slot, v1Dir + inc1, inc1, _CacheFold.w);
                v1Slot = ULTRART_CACHE_NONE;
            }
        }

        if (last) break;

        float3 specT = ToLight(specW);
        float3 diffT = diffuse * lit;
        float ws = PtLuma(specT), wd = PtLuma(diffT);
        if (ws + wd < 1e-5)
        {
            if (recordCache && v1Slot != ULTRART_CACHE_NONE)
            {
                float3 v1Dir = float3(f16tof32(v1DirectHalf.x), f16tof32(v1DirectHalf.x >> 16), f16tof32(v1DirectHalf.y));
                CacheAccumulate(v1Slot, v1Dir, 0, _CacheFold.w);
                v1Slot = ULTRART_CACHE_NONE;
            }
            break;
        }
        float pSpec = ws / (ws + wd);
        r.Origin = hp + hn * 0.02;
        r.TMin = 0.0;
        r.TMax = 1.0e4;
        if (Rand(rng) < pSpec)
        {
            if (recordCache && b == 1) v1Slot = ULTRART_CACHE_NONE;
            T *= specT / pSpec;
            r.Direction = ReflectionDirection(hn, r.Direction, mat.roughness, rng);
            cone = GlossyCone(cone, mat.roughness);
            specular = true;
            effectW = EffectLobeWeight(mat.roughness);
        }
        else
        {
            T *= diffT / (1.0 - pSpec);
            r.Direction = CosineHemisphere(hn, Rand(rng), Rand(rng));
            cone = DiffuseCone(cone);
            specular = false;
            nPrev = hn;
            skyMis = skyNee;
        }

        // Russian roulette: dim paths are thinned, the survivors weighted up (skip at b == 1 on cache-write warps so v1 completes).
        if (_PtParams.w > 0.0 && !(recordCache && b == 1))
        {
            float q = saturate(max(T.r, max(T.g, T.b)) / _PtParams.w);
            if (q < 1.0)
            {
                if (Rand(rng) >= q) break;
                T /= q;
            }
        }
    }
    return max(L, 0.0); // also drops NaN
}

// More light samples at the primary hit (RayGenBody averages them into `direct` and g_PlayerBlocked). Only with RIS
// (_LightSampling 1; reference already takes every light). DLSS RR gets its direct light this way: uncorrelated from
// frame to frame, with the noise bought down by samples instead of by reuse (docs/dlss.md). RayGenBody runs them in the
// same loop as the first sample: one inlined copy of the light sampler and its shadow rays.
int PtLightSamples() { return _LightSampling == 1 ? clamp((int)_PtParams2.w, 1, 4) : 1; }

int PtPaths() { return clamp((int)_PtParams.x, 1, 4); }
int PtBounces() { return clamp((int)_PtParams.y, 1, 4); }

// The secondary paths of a primary hit, both lobes in one loop: PtPath (its traces, light samples, portals, transparents
// and cache tail) is inlined once instead of once per lobe, which nearly doubled RayGenPT's code and TraceRay sites
// (docs/performance.md, "One shadow-ray trace site"). The diffuse paths run first, then the specular ones.
// pos: primary hit; n: shading normal (per-texel detail); nv: vertex normal (ray offset, hemisphere test); dir: the
// camera ray's direction at the hit; cone: the camera pixel's ray cone at the hit (width, spread angle).
//   diffuse    indirect = the mean of N cosine-sampled paths (the cosine pdf cancels Lambert's cos / pi), each clamped
//              by the firefly limit; the first one refreshes the cache (cacheWrite: vertex 0 = pos with v0Direct)
//   spec       refl = radiance along the reflection direction(s), as TraceReflection returns it (display units: every
//              sample is converted on its own, the reflection filter works on displayed values); one path on a mirror
//              (one direction: more would only average the lighting noise behind it). dist: the first specular path's
//              hit distance (1000 = sky).
void PtLobes(float3 pos, float3 n, float3 nv, float3 dir, float roughness, float2 cone, bool diffuse, bool spec,
             bool cacheWrite, float3 v0Direct, inout uint rng, out float3 indirect, out float3 refl, out float dist)
{
    int paths = PtPaths();
    int bounces = PtBounces();
    bool glossy = roughness >= 0.03;
    int nDiff = diffuse ? paths : 0;
    int nSpec = spec ? (glossy ? paths : 1) : 0;
    uint v0Slot = ULTRART_CACHE_NONE;
    uint2 v0DirectHalf = 0;
    if (cacheWrite && diffuse)
    {
        v0Slot = CacheInsert(pos, nv);
        v0DirectHalf = PackEmissionHalf(v0Direct);
    }
    float3 sumD = 0, sumS = 0;
    dist = 1000.0;
    [loop] for (int s = 0; s < nDiff + nSpec; s++)
    {
        bool specular = s >= nDiff;
        int k = specular ? s - nDiff : s; // this path's index within its lobe
        RayDesc r;
        r.Origin = pos + nv * 0.02;
        if (specular)
        {
            r.Direction = ReflectionDirection(n, dir, roughness, rng);
            if (dot(r.Direction, nv) < 1e-3) r.Direction = reflect(dir, nv); // detail normal tilted the lobe below the surface
        }
        else
        {
            // Stratified over the paths in the radial coordinate.
            r.Direction = CosineHemisphere(n, ((float)k + Rand(rng)) / (float)paths, Rand(rng));
            if (dot(r.Direction, nv) < 1e-3) r.Direction = reflect(r.Direction, nv); // detail normal: stay above the surface
        }
        r.TMin = 0.0;
        r.TMax = 1.0e4;
        float effectW = 1.0;
        float2 pathCone = DiffuseCone(cone);
        uint slot = k == 0 ? v0Slot : ULTRART_CACHE_NONE;
        if (specular)
        {
            effectW = EffectLobeWeight(roughness);
            pathCone = GlossyCone(cone, glossy ? roughness : 0.0);
            slot = ULTRART_CACHE_NONE;
        }
        float d;
        float3 L = PtPath(r, specular, n, effectW, pathCone, bounces, slot, v0DirectHalf, rng, d);
        if (specular)
        {
            float3 c = LightToDisplay(L);
            if (k == 0) dist = d;
            if (glossy)
            {
                float l = PtLuma(c);
                if (l > _ReflMaxRadiance) c *= _ReflMaxRadiance / l;
            }
            sumS += c;
        }
        else
        {
            float l = PtLuma(L);
            if (_PtParams2.x > 0.0 && l > _PtParams2.x) L *= _PtParams2.x / l;
            sumD += L;
        }
    }
    indirect = nDiff > 0 ? sumD / (float)nDiff : 0.0;
    refl = nSpec > 0 ? sumS / (float)nSpec : 0.0;
}

#endif
