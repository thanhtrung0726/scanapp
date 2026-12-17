#include <metal_stdlib>
using namespace metal;

constant uint HASH_MASK = 65535u;
constant float INV_INT16_MAX = 1.0f / 32767.0f;

struct BilateralParams {
    int width;
    int height;
    float lo;
    float hi;
    int roiX0;
    int roiX1;
    int roiY0;
    int roiY1;
};

struct IntegrateSparseParams {
    float4x4 toCam;
    float4 intrinsics;         // fxRef, fyRef, cxRef, cyRef
    float4 refAndDistCenter;   // refW, refH, distCenter.x, distCenter.y
    float4 limits;             // lo, hi, truncFront, truncBack
    float4 scaleAndRadius;     // sx, sy, maxRadius, voxelSize
    int width;
    int height;
    int lutCount;
    int visibleCount;
    int roiX0;
    int roiX1;
    int roiY0;
    int roiY1;
};

struct RaycastSparseParams {
    float4x4 camPose;
    float4 boxMinAndVoxel;     // worldBoxMin.xyz, voxelSize
    float4 boxMaxAndTrunc;     // worldBoxMax.xyz, truncFront
    float4 intrinsics;         // fx, fy, cx, cy
    float4 depthAndStep;       // minDepth, maxDepth, stepFine, stepEmpty
    int outW;
    int outH;
    int useRayLUT;
    int lutW;
    int lutH;
    int minWeight;
    int stepScale;
    int pad0;
    int roiOutX0;
    int roiOutX1;
    int roiOutY0;
    int roiOutY1;
};

struct GPUSample {
    float4 pAndValid;          // p.xyz, valid (1.0 or 0.0)
    float4 nAndPad;            // n.xyz, 0.0
};

inline uint hashBlock(int3 b) {
    uint h = (uint(b.x) * 73856093u) ^ (uint(b.y) * 19349663u) ^ (uint(b.z) * 83492791u);
    return h & HASH_MASK;
}

inline int lookupBlock(device const int4* hashTable, int3 b) {
    uint h = hashBlock(b);
    for (int probe = 0; probe < 64; ++probe) {
        int4 entry = hashTable[h];
        if (entry.w < 0) return -1;
        if (entry.x == b.x && entry.y == b.y && entry.z == b.z) return entry.w;
        h = (h + 1u) & HASH_MASK;
    }
    return -1;
}

inline bool sampleSparseVoxel(
    device const int4* hashTable,
    device const short* sdfPool,
    device const uchar* weightPool,
    int3 g,
    int minW,
    thread float& outSdf
) {
    int3 b = g >> 3;
    int ptr = lookupBlock(hashTable, b);
    if (ptr < 0) return false;
    int3 l = g & 7;
    uint idx = uint(ptr) * 512u + uint((l.z << 6) | (l.y << 3) | l.x);
    if (int(weightPool[idx]) < minW) return false;
    outSdf = float(sdfPool[idx]) * INV_INT16_MAX;
    return true;
}

inline bool sampleSparseTrilinear(
    device const int4* hashTable,
    device const short* sdfPool,
    device const uchar* weightPool,
    float3 fp,
    int minW,
    thread float& outVal
) {
    int3 i0 = int3(floor(fp));
    float3 f = fp - float3(i0);

    float s000, s100, s010, s110, s001, s101, s011, s111;
    if (!sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(0, 0, 0), minW, s000) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(1, 0, 0), minW, s100) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(0, 1, 0), minW, s010) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(1, 1, 0), minW, s110) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(0, 0, 1), minW, s001) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(1, 0, 1), minW, s101) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(0, 1, 1), minW, s011) ||
        !sampleSparseVoxel(hashTable, sdfPool, weightPool, i0 + int3(1, 1, 1), minW, s111)) {
        return false;
    }

    float c00 = s000 * (1.0f - f.x) + s100 * f.x;
    float c10 = s010 * (1.0f - f.x) + s110 * f.x;
    float c01 = s001 * (1.0f - f.x) + s101 * f.x;
    float c11 = s011 * (1.0f - f.x) + s111 * f.x;
    float c0 = c00 * (1.0f - f.y) + c10 * f.y;
    float c1 = c01 * (1.0f - f.y) + c11 * f.y;
    outVal = c0 * (1.0f - f.z) + c1 * f.z;
    return true;
}

kernel void clearHashTable(
    device int4* hashTable [[buffer(0)]],
    constant int& count [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (int(gid) >= count) return;
    hashTable[gid] = int4(0, 0, 0, -1);
}

kernel void bilateralFilterDepth(
    device const float* inDepth [[buffer(0)]],
    device float* outDepth [[buffer(1)]],
    constant BilateralParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int x = int(gid.x);
    int y = int(gid.y);
    if (x >= p.width || y >= p.height) return;

    int idx = y * p.width + x;
    if (x < p.roiX0 - 2 || x > p.roiX1 + 2 || y < p.roiY0 - 2 || y > p.roiY1 + 2) {
        outDepth[idx] = 0.0f;
        return;
    }
    float zc = inDepth[idx];
    if (!(zc > p.lo && zc < p.hi)) {
        outDepth[idx] = 0.0f;
        return;
    }

    float sumZ = 0.0f;
    float sumW = 0.0f;
    int y0 = max(0, y - 2);
    int y1 = min(p.height - 1, y + 2);
    int x0 = max(0, x - 2);
    int x1 = min(p.width - 1, x + 2);

    for (int yy = y0; yy <= y1; ++yy) {
        float dy = float(yy - y);
        float dy2 = dy * dy;
        int rowBase = yy * p.width;
        for (int xx = x0; xx <= x1; ++xx) {
            float zn = inDepth[rowBase + xx];
            if (!(zn > p.lo && zn < p.hi)) continue;
            float dz = zn - zc;
            if (fabs(dz) < 0.003f) {
                float dx = float(xx - x);
                float ws = exp(-(dx * dx + dy2) * 0.1953125f);
                float wr = exp(-(dz * dz) * 154320.98765f);
                float wgt = ws * wr;
                sumZ += zn * wgt;
                sumW += wgt;
            }
        }
    }
    outDepth[idx] = (sumW > 0.0f) ? (sumZ / sumW) : zc;
}

kernel void integrateSparseTSDF(
    device short* sdfPool [[buffer(0)]],
    device uchar* weightPool [[buffer(1)]],
    device const int4* blockCoords [[buffer(2)]],
    device const int* visibleBlocks [[buffer(3)]],
    device const float* filtDepth [[buffer(4)]],
    device const float* rayLUTX [[buffer(5)]],
    device const float* rayLUTY [[buffer(6)]],
    device const float* fwdLut [[buffer(7)]],
    constant IntegrateSparseParams& p [[buffer(8)]],
    uint gid [[thread_position_in_grid]]
) {
    int blockSlot = int(gid >> 9);
    if (blockSlot >= p.visibleCount) return;

    int blockPtr = visibleBlocks[blockSlot];
    if (blockPtr < 0) return;

    uint localIdx = gid & 511u;
    uint voxelIdx = uint(blockPtr) * 512u + localIdx;
    uchar rawW = weightPool[voxelIdx];
    if (rawW == 255) return;

    int lx = int(localIdx & 7u);
    int ly = int((localIdx >> 3) & 7u);
    int lz = int((localIdx >> 6) & 7u);
    int3 bCoord = blockCoords[blockPtr].xyz;
    int3 gCoord = bCoord * 8 + int3(lx, ly, lz);

    float voxelSize = p.scaleAndRadius.w;
    float3 pWorld = (float3(gCoord) + 0.5f) * voxelSize;
    float3 pCam = (p.toCam * float4(pWorld, 1.0f)).xyz;

    float lo = p.limits.x;
    float hi = p.limits.y;
    if (!(pCam.z > lo && pCam.z < hi)) return;

    float fxRef = p.intrinsics.x;
    float fyRef = p.intrinsics.y;
    float cxRef = p.intrinsics.z;
    float cyRef = p.intrinsics.w;
    float2 distCenter = p.refAndDistCenter.zw;
    float sx = p.scaleAndRadius.x;
    float sy = p.scaleAndRadius.y;
    float maxRadius = p.scaleAndRadius.z;

    float uRect = pCam.x * fxRef / pCam.z + cxRef;
    float vRect = pCam.y * fyRef / pCam.z + cyRef;

    float uDistRef = uRect;
    float vDistRef = vRect;
    if (p.lutCount > 1 && maxRadius > 1e-3f) {
        float vx = uRect - distCenter.x;
        float vy = vRect - distCenter.y;
        float r = sqrt(vx * vx + vy * vy);
        float countMinus1 = float(p.lutCount - 1);
        float mag = 0.0f;
        if (r < maxRadius) {
            float scaled = r * countMinus1 / maxRadius;
            int li = clamp(int(floor(scaled)), 0, p.lutCount - 2);
            float frac = scaled - float(li);
            mag = (1.0f - frac) * fwdLut[li] + frac * fwdLut[li + 1];
        } else {
            mag = fwdLut[p.lutCount - 1];
        }
        float safeMag = (fabs(mag) < 0.35f) ? mag : 0.0f;
        uDistRef = distCenter.x + vx * (1.0f + safeMag);
        vDistRef = distCenter.y + vy * (1.0f + safeMag);
    }

    int u = int(floor(uDistRef * sx));
    int v = int(floor(vDistRef * sy));
    if (u < p.roiX0 || u > p.roiX1 || v < p.roiY0 || v > p.roiY1) return;

    int row = v * p.width;
    float z = filtDepth[row + u];
    if (!(z > lo && z < hi)) return;

    float truncFront = p.limits.z;
    float truncBack = p.limits.w;
    float diff = z - pCam.z;
    if (diff < -truncBack || diff > truncFront) return;

    float a = filtDepth[row + u - 2];
    float b = filtDepth[row + u + 2];
    float c = filtDepth[(v - 2) * p.width + u];
    float d = filtDepth[(v + 2) * p.width + u];
    if (!(a > lo && a < hi && b > lo && b < hi && c > lo && c < hi && d > lo && d < hi)) return;
    if (fabs(a - z) >= 0.005f || fabs(b - z) >= 0.005f ||
        fabs(c - z) >= 0.005f || fabs(d - z) >= 0.005f) return;

    int iCenter = row + u;
    int iA = row + u - 2;
    int iB = row + u + 2;
    int iC = (v - 2) * p.width + u;
    int iD = (v + 2) * p.width + u;

    float3 pSurf = float3(rayLUTX[iCenter] * z, rayLUTY[iCenter] * z, z);
    float3 pA = float3(rayLUTX[iA] * a, rayLUTY[iA] * a, a);
    float3 pB = float3(rayLUTX[iB] * b, rayLUTY[iB] * b, b);
    float3 pC = float3(rayLUTX[iC] * c, rayLUTY[iC] * c, c);
    float3 pD = float3(rayLUTX[iD] * d, rayLUTY[iD] * d, d);

    float3 rawN = cross(pB - pA, pD - pC);
    float nLen = length(rawN);
    if (nLen <= 1e-6f) return;
    float3 nrm = rawN / nLen;
    if (dot(nrm, pSurf) > 0.0f) nrm = -nrm;

    float cosTheta = max(0.0f, -dot(nrm, normalize(pSurf)));
    if (cosTheta <= 0.34f) return;

    float tsdf = clamp(diff / truncFront, -1.0f, 1.0f);
    float wAdd = max(1.5f, 8.0f * cosTheta * cosTheta);
    float oldW = float(rawW);
    float oldSdf = float(sdfPool[voxelIdx]) * INV_INT16_MAX;
    float totalW = oldW + wAdd;
    float newSdf = clamp((oldSdf * oldW + tsdf * wAdd) / totalW, -1.0f, 1.0f);

    sdfPool[voxelIdx] = short(clamp(round(newSdf * 32767.0f), -32767.0f, 32767.0f));
    weightPool[voxelIdx] = (totalW >= 250.0f && fabs(newSdf) < 0.70f)
        ? 255
        : uchar(min(249.0f, totalW));
}

inline bool marchSparseTSDF(
    device const int4* hashTable,
    device const short* sdfPool,
    device const uchar* weightPool,
    constant RaycastSparseParams& p,
    float3 camPos,
    float3 dWorld,
    thread float3& outHit,
    thread float3& outNrm
) {
    float3 boxMin = p.boxMinAndVoxel.xyz;
    float3 boxMax = p.boxMaxAndTrunc.xyz;
    float tEnter = p.depthAndStep.x;
    float tExit = p.depthAndStep.y;

    for (int axis = 0; axis < 3; ++axis) {
        float dirC = dWorld[axis];
        if (fabs(dirC) < 1e-7f) {
            if (camPos[axis] < boxMin[axis] || camPos[axis] > boxMax[axis]) return false;
        } else {
            float invD = 1.0f / dirC;
            float t0 = (boxMin[axis] - camPos[axis]) * invD;
            float t1 = (boxMax[axis] - camPos[axis]) * invD;
            tEnter = max(tEnter, min(t0, t1));
            tExit = min(tExit, max(t0, t1));
        }
    }
    if (!(tEnter < tExit)) return false;

    float voxelSize = p.boxMinAndVoxel.w;
    float invVoxel = 1.0f / voxelSize;
    float truncFront = p.boxMaxAndTrunc.w;
    float stepFine = p.depthAndStep.z;
    float stepEmpty = p.depthAndStep.w;

    float t = tEnter;
    bool prevValid = false;
    float prevS = 1.0f;
    float prevT = tEnter;

    while (t < tExit) {
        float3 pt = camPos + dWorld * t;
        int3 g = int3(floor(pt * invVoxel));
        int3 b = g >> 3;
        int ptr = lookupBlock(hashTable, b);

        if (ptr < 0) {
            prevValid = false;
            t += stepEmpty;
            continue;
        }

        int3 l = g & 7;
        uint idx = uint(ptr) * 512u + uint((l.z << 6) | (l.y << 3) | l.x);
        if (int(weightPool[idx]) < p.minWeight) {
            prevValid = false;
            t += voxelSize * 1.2f;
            continue;
        }

        float s = float(sdfPool[idx]) * INV_INT16_MAX;
        if (s <= 0.0f) {
            if (prevValid && prevS > 0.0f) {
                float tHit = prevT + (prevS / (prevS - s)) * (t - prevT);
                float3 pHit = camPos + dWorld * tHit;
                float3 fp = pHit * invVoxel - 0.5f;

                float sxP, sxM, syP, syM, szP, szM;
                float3 grad = float3(0.0f);
                bool hasGrad = false;
                if (sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp + float3(1.0f, 0.0f, 0.0f), p.minWeight, sxP) &&
                    sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp - float3(1.0f, 0.0f, 0.0f), p.minWeight, sxM) &&
                    sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp + float3(0.0f, 1.0f, 0.0f), p.minWeight, syP) &&
                    sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp - float3(0.0f, 1.0f, 0.0f), p.minWeight, syM) &&
                    sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp + float3(0.0f, 0.0f, 1.0f), p.minWeight, szP) &&
                    sampleSparseTrilinear(hashTable, sdfPool, weightPool, fp - float3(0.0f, 0.0f, 1.0f), p.minWeight, szM)) {
                    grad = float3(sxP - sxM, syP - syM, szP - szM);
                    hasGrad = true;
                } else if (sampleSparseVoxel(hashTable, sdfPool, weightPool, g + int3(1, 0, 0), 1, sxP) &&
                           sampleSparseVoxel(hashTable, sdfPool, weightPool, g - int3(1, 0, 0), 1, sxM) &&
                           sampleSparseVoxel(hashTable, sdfPool, weightPool, g + int3(0, 1, 0), 1, syP) &&
                           sampleSparseVoxel(hashTable, sdfPool, weightPool, g - int3(0, 1, 0), 1, syM) &&
                           sampleSparseVoxel(hashTable, sdfPool, weightPool, g + int3(0, 0, 1), 1, szP) &&
                           sampleSparseVoxel(hashTable, sdfPool, weightPool, g - int3(0, 0, 1), 1, szM)) {
                    grad = float3(sxP - sxM, syP - syM, szP - szM);
                    hasGrad = true;
                }

                if (hasGrad) {
                    float gLen = length(grad);
                    if (gLen > 1e-5f) {
                        float3 nrm = grad / gLen;
                        if (dot(nrm, dWorld) > 0.0f) nrm = -nrm;
                        outHit = pHit;
                        outNrm = nrm;
                        return true;
                    }
                }
            }
            return false;
        } else {
            prevS = s;
            prevT = t;
            prevValid = true;
            t += (s > 0.5f) ? max(stepFine, s * truncFront * 0.65f) : stepFine;
        }
    }
    return false;
}

kernel void raycastSparseICP(
    device const int4* hashTable [[buffer(0)]],
    device const short* sdfPool [[buffer(1)]],
    device const uchar* weightPool [[buffer(2)]],
    device GPUSample* outSamples [[buffer(3)]],
    constant RaycastSparseParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int u = int(gid.x);
    int v = int(gid.y);
    if (u >= p.outW || v >= p.outH) return;

    int outIdx = v * p.outW + u;
    if (u < p.roiOutX0 || u > p.roiOutX1 || v < p.roiOutY0 || v > p.roiOutY1) {
        outSamples[outIdx].pAndValid = float4(0.0f);
        outSamples[outIdx].nAndPad = float4(0.0f);
        return;
    }

    float px = float(u) * float(p.stepScale) + 0.5f * float(p.stepScale);
    float py = float(v) * float(p.stepScale) + 0.5f * float(p.stepScale);
    float3 dCam = normalize(float3((px - p.intrinsics.z) / p.intrinsics.x,
                                   (py - p.intrinsics.w) / p.intrinsics.y,
                                   1.0f));
    float3 dWorld = p.camPose.columns[0].xyz * dCam.x
                  + p.camPose.columns[1].xyz * dCam.y
                  + p.camPose.columns[2].xyz * dCam.z;
    float3 camPos = p.camPose.columns[3].xyz;

    float3 pHit, nrm;
    if (marchSparseTSDF(hashTable, sdfPool, weightPool, p, camPos, dWorld, pHit, nrm)) {
        outSamples[outIdx].pAndValid = float4(pHit, 1.0f);
        outSamples[outIdx].nAndPad = float4(nrm, 0.0f);
    } else {
        outSamples[outIdx].pAndValid = float4(0.0f);
        outSamples[outIdx].nAndPad = float4(0.0f);
    }
}

kernel void raycastSparseLive(
    device const int4* hashTable [[buffer(0)]],
    device const short* sdfPool [[buffer(1)]],
    device const uchar* weightPool [[buffer(2)]],
    device const float* rayLUTX [[buffer(3)]],
    device const float* rayLUTY [[buffer(4)]],
    device uchar4* outBGRA [[buffer(5)]],
    constant RaycastSparseParams& p [[buffer(6)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int u = int(gid.x);
    int v = int(gid.y);
    if (u >= p.outW || v >= p.outH) return;

    int outIdx = v * p.outW + u;
    if (u < p.roiOutX0 || u > p.roiOutX1 || v < p.roiOutY0 || v > p.roiOutY1) {
        outBGRA[outIdx] = uchar4(0, 0, 0, 0);
        return;
    }

    float3 dCam;
    if (p.useRayLUT != 0) {
        int xFull = clamp(u * p.stepScale, 0, p.lutW - 1);
        int yFull = clamp(v * p.stepScale, 0, p.lutH - 1);
        int li = yFull * p.lutW + xFull;
        dCam = normalize(float3(rayLUTX[li], rayLUTY[li], 1.0f));
    } else {
        float px = float(u) * float(p.stepScale) + 0.5f * float(p.stepScale);
        float py = float(v) * float(p.stepScale) + 0.5f * float(p.stepScale);
        dCam = normalize(float3((px - p.intrinsics.z) / p.intrinsics.x,
                                (py - p.intrinsics.w) / p.intrinsics.y,
                                1.0f));
    }

    float3 dWorld = p.camPose.columns[0].xyz * dCam.x
                  + p.camPose.columns[1].xyz * dCam.y
                  + p.camPose.columns[2].xyz * dCam.z;
    float3 camPos = p.camPose.columns[3].xyz;

    float3 pHit, nrm;
    if (!marchSparseTSDF(hashTable, sdfPool, weightPool, p, camPos, dWorld, pHit, nrm)) {
        outBGRA[outIdx] = uchar4(0, 0, 0, 0);
        return;
    }

    float3 viewDir = -dWorld;
    float headLight = max(0.0f, dot(nrm, viewDir));
    float3 keyDir = normalize(viewDir + p.camPose.columns[0].xyz * 0.40f - p.camPose.columns[1].xyz * 0.55f);
    float keyLight = max(0.0f, dot(nrm, keyDir));
    float rim = pow(clamp(1.0f - headLight, 0.0f, 1.0f), 2.5f);

    float shade = clamp(0.32f + 0.54f * headLight + 0.22f * keyLight + 0.06f * rim, 0.0f, 1.15f);
    float3 baseColor = float3(0.22f, 0.78f, 0.45f) * shade;
    float spec = pow(max(0.0f, dot(nrm, normalize(viewDir + keyDir))), 16.0f) * 0.08f;
    float3 col = clamp(baseColor + float3(spec), 0.0f, 1.0f);

    float alpha = 0.90f;
    uchar b = uchar(clamp(col.z * alpha * 255.0f, 0.0f, 255.0f));
    uchar g = uchar(clamp(col.y * alpha * 255.0f, 0.0f, 255.0f));
    uchar r = uchar(clamp(col.x * alpha * 255.0f, 0.0f, 255.0f));
    uchar a = uchar(alpha * 255.0f);
    outBGRA[outIdx] = uchar4(b, g, r, a);
}
