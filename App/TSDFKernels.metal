#include <metal_stdlib>
using namespace metal;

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

struct IntegrateParams {
    float4x4 toCam;
    float4 originAndVoxel;     // origin.xyz, voxelSize
    float4 intrinsics;         // fxRef, fyRef, cxRef, cyRef
    float4 refAndDistCenter;   // refW, refH, distCenter.x, distCenter.y
    float4 limits;             // lo, hi, truncFront, truncBack
    float4 scaleAndRadius;     // sx, sy, maxRadius, 0
    int n;
    int width;
    int height;
    int lutCount;
    int minX;
    int maxX;
    int minY;
    int maxY;
    int minZ;
    int maxZ;
    int roiX0;
    int roiX1;
    int roiY0;
    int roiY1;
    int pad0;
    int pad1;
};

struct RaycastParams {
    float4x4 camPose;
    float4 originAndVoxel;     // origin.xyz, voxelSize
    float4 boxMinAndTrunc;     // boxMin.xyz, truncFront
    float4 boxMaxAndMinW;      // boxMax.xyz, minDepth
    float4 intrinsics;         // fx, fy, cx, cy
    float4 depthAndScale;      // maxDepth, stepFine, stepEmpty, 0
    int n;
    int outW;
    int outH;
    int useRayLUT;
    int lutW;
    int lutH;
    int minWeight;
    int stepScale;
};

struct GPUSample {
    float4 pAndValid;          // p.xyz, valid (1.0 or 0.0)
    float4 nAndPad;            // n.xyz, 0.0
};

kernel void clearTSDF(
    device float* sdf [[buffer(0)]],
    device uchar* weight [[buffer(1)]],
    constant int& total [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (int(gid) >= total) return;
    sdf[gid] = 1.0f;
    weight[gid] = 0;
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
                float ws = exp(-(dx * dx + dy2) * 0.1953125f);        // 2 * sigma_d^2 = 5.12 (sigma_d=1.6)
                float wr = exp(-(dz * dz) * 154320.98765f);          // 2 * sigma_r^2 = 6.48e-6 (sigma_r=0.0018m)
                float wgt = ws * wr;
                sumZ += zn * wgt;
                sumW += wgt;
            }
        }
    }
    outDepth[idx] = (sumW > 0.0f) ? (sumZ / sumW) : zc;
}

kernel void integrateTSDF(
    device float* sdf [[buffer(0)]],
    device uchar* weight [[buffer(1)]],
    device const float* filtDepth [[buffer(2)]],
    device const float* rayLUTX [[buffer(3)]],
    device const float* rayLUTY [[buffer(4)]],
    device const float* fwdLut [[buffer(5)]],
    constant IntegrateParams& p [[buffer(6)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int gx = p.minX + int(gid.x);
    int gy = p.minY + int(gid.y);
    int n = p.n;
    if (gx < 1 || gx >= n - 1 || gy < 1 || gy >= n - 1 || gx > p.maxX || gy > p.maxY) return;

    float3 origin = p.originAndVoxel.xyz;
    float voxelSize = p.originAndVoxel.w;
    float fxRef = p.intrinsics.x;
    float fyRef = p.intrinsics.y;
    float cxRef = p.intrinsics.z;
    float cyRef = p.intrinsics.w;
    float2 distCenter = p.refAndDistCenter.zw;
    float lo = p.limits.x;
    float hi = p.limits.y;
    float truncFront = p.limits.z;
    float truncBack = p.limits.w;
    float sx = p.scaleAndRadius.x;
    float sy = p.scaleAndRadius.y;
    float maxRadius = p.scaleAndRadius.z;

    bool hasFwd = (p.lutCount > 1 && maxRadius > 1e-3f);
    float countMinus1 = float(p.lutCount - 1);
    uint un = uint(n);
    uint strideZ = un * un;
    uint xyOffset = uint(gy) * un + uint(gx);
    int z0 = max(1, p.minZ);
    int z1 = min(n - 2, p.maxZ);

    for (int gz = z0; gz <= z1; ++gz) {
        uint idx = uint(gz) * strideZ + xyOffset;
        uchar rawW = weight[idx];
        if (rawW == 255) continue;

        float3 pWorld = origin + (float3(float(gx), float(gy), float(gz)) + 0.5f) * voxelSize;
        float3 pCam = (p.toCam * float4(pWorld, 1.0f)).xyz;
        if (!(pCam.z > lo && pCam.z < hi && fabs(pCam.x) < 0.145f && fabs(pCam.y) < 0.145f)) continue;

        float uRect = pCam.x * fxRef / pCam.z + cxRef;
        float vRect = pCam.y * fyRef / pCam.z + cyRef;

        float uDistRef = uRect;
        float vDistRef = vRect;
        if (hasFwd) {
            float vx = uRect - distCenter.x;
            float vy = vRect - distCenter.y;
            float r = sqrt(vx * vx + vy * vy);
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
        if (u < p.roiX0 || u > p.roiX1 || v < p.roiY0 || v > p.roiY1) continue;

        int row = v * p.width;
        float z = filtDepth[row + u];
        if (!(z > lo && z < hi)) continue;

        float diff = z - pCam.z;
        if (diff < -truncBack || diff > truncFront) continue;

        float a = filtDepth[row + u - 2];
        float b = filtDepth[row + u + 2];
        float c = filtDepth[(v - 2) * p.width + u];
        float d = filtDepth[(v + 2) * p.width + u];
        if (!(a > lo && a < hi && b > lo && b < hi && c > lo && c < hi && d > lo && d < hi)) continue;
        if (fabs(a - z) >= 0.005f || fabs(b - z) >= 0.005f ||
            fabs(c - z) >= 0.005f || fabs(d - z) >= 0.005f) continue;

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
        if (nLen <= 1e-6f) continue;
        float3 nrm = rawN / nLen;
        if (dot(nrm, pSurf) > 0.0f) nrm = -nrm;

        float cosTheta = max(0.0f, -dot(nrm, normalize(pSurf)));
        if (cosTheta <= 0.34f) continue;

        float tsdf = clamp(diff / truncFront, -1.0f, 1.0f);
        float wAdd = max(1.5f, 8.0f * cosTheta * cosTheta);
        float oldW = float(rawW);
        float totalW = oldW + wAdd;
        float newSdf = (sdf[idx] * oldW + tsdf * wAdd) / totalW;
        sdf[idx] = newSdf;
        weight[idx] = (totalW >= 250.0f && fabs(newSdf) < 0.70f)
            ? 255
            : uchar(min(249.0f, totalW));
    }
}

inline bool sampleTrilinear(
    device const float* sdf,
    device const uchar* weight,
    int n,
    int n2,
    uint strideZ,
    float fxv,
    float fyv,
    float fzv,
    int minW,
    thread float& outVal
) {
    int ix = int(floor(fxv));
    int iy = int(floor(fyv));
    int iz = int(floor(fzv));
    if (ix < 1 || ix >= n2 || iy < 1 || iy >= n2 || iz < 1 || iz >= n2) return false;

    float tx = fxv - float(ix);
    float ty = fyv - float(iy);
    float tz = fzv - float(iz);
    uint un = uint(n);
    uint i000 = uint(iz) * strideZ + uint(iy) * un + uint(ix);
    uint i100 = i000 + 1;
    uint i010 = i000 + un;
    uint i110 = i010 + 1;
    uint i001 = i000 + strideZ;
    uint i101 = i001 + 1;
    uint i011 = i010 + strideZ;
    uint i111 = i011 + 1;

    if (int(weight[i000]) < minW || int(weight[i100]) < minW ||
        int(weight[i010]) < minW || int(weight[i110]) < minW ||
        int(weight[i001]) < minW || int(weight[i101]) < minW ||
        int(weight[i011]) < minW || int(weight[i111]) < minW) {
        return false;
    }

    float c00 = sdf[i000] * (1.0f - tx) + sdf[i100] * tx;
    float c10 = sdf[i010] * (1.0f - tx) + sdf[i110] * tx;
    float c01 = sdf[i001] * (1.0f - tx) + sdf[i101] * tx;
    float c11 = sdf[i011] * (1.0f - tx) + sdf[i111] * tx;
    float c0 = c00 * (1.0f - ty) + c10 * ty;
    float c1 = c01 * (1.0f - ty) + c11 * ty;
    outVal = c0 * (1.0f - tz) + c1 * tz;
    return true;
}

inline bool marchTSDF(
    device const float* sdf,
    device const uchar* weight,
    constant RaycastParams& p,
    float3 camPos,
    float3 dWorld,
    thread float3& outHit,
    thread float3& outNrm
) {
    float3 boxMin = p.boxMinAndTrunc.xyz;
    float3 boxMax = p.boxMaxAndMinW.xyz;
    float tEnter = p.boxMaxAndMinW.w;
    float tExit = p.depthAndScale.x;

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

    int n = p.n;
    int n1 = n - 1;
    int n2 = n - 2;
    uint un = uint(n);
    uint strideZ = un * un;
    float3 origin = p.originAndVoxel.xyz;
    float invVoxel = 1.0f / p.originAndVoxel.w;
    float truncFront = p.boxMinAndTrunc.w;
    float stepFine = p.depthAndScale.y;
    float stepEmpty = p.depthAndScale.z;

    float t = tEnter;
    bool prevValid = false;
    float prevS = 1.0f;
    float prevT = tEnter;

    while (t < tExit) {
        float3 pt = camPos + dWorld * t;
        int gx = int(floor((pt.x - origin.x) * invVoxel));
        int gy = int(floor((pt.y - origin.y) * invVoxel));
        int gz = int(floor((pt.z - origin.z) * invVoxel));

        if (gx < 1 || gx >= n1 || gy < 1 || gy >= n1 || gz < 1 || gz >= n1) {
            prevValid = false;
            t += stepEmpty;
            continue;
        }

        uint idx = uint(gz) * strideZ + uint(gy) * un + uint(gx);
        if (int(weight[idx]) < p.minWeight) {
            prevValid = false;
            t += stepEmpty;
            continue;
        }

        float s = sdf[idx];
        if (s <= 0.0f) {
            if (prevValid && prevS > 0.0f) {
                float tHit = prevT + (prevS / (prevS - s)) * (t - prevT);
                float3 pHit = camPos + dWorld * tHit;
                float hx = (pHit.x - origin.x) * invVoxel;
                float hy = (pHit.y - origin.y) * invVoxel;
                float hz = (pHit.z - origin.z) * invVoxel;

                float sxP, sxM, syP, syM, szP, szM;
                float3 grad = float3(0.0f);
                bool hasGrad = false;
                if (sampleTrilinear(sdf, weight, n, n2, strideZ, hx + 1.0f, hy, hz, p.minWeight, sxP) &&
                    sampleTrilinear(sdf, weight, n, n2, strideZ, hx - 1.0f, hy, hz, p.minWeight, sxM) &&
                    sampleTrilinear(sdf, weight, n, n2, strideZ, hx, hy + 1.0f, hz, p.minWeight, syP) &&
                    sampleTrilinear(sdf, weight, n, n2, strideZ, hx, hy - 1.0f, hz, p.minWeight, syM) &&
                    sampleTrilinear(sdf, weight, n, n2, strideZ, hx, hy, hz + 1.0f, p.minWeight, szP) &&
                    sampleTrilinear(sdf, weight, n, n2, strideZ, hx, hy, hz - 1.0f, p.minWeight, szM)) {
                    grad = float3(sxP - sxM, syP - syM, szP - szM);
                    hasGrad = true;
                } else {
                    grad = float3(
                        sdf[idx + 1] - sdf[idx - 1],
                        sdf[idx + un] - sdf[idx - un],
                        sdf[idx + strideZ] - sdf[idx - strideZ]
                    );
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

kernel void raycastICP(
    device const float* sdf [[buffer(0)]],
    device const uchar* weight [[buffer(1)]],
    device GPUSample* outSamples [[buffer(2)]],
    constant RaycastParams& p [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int u = int(gid.x);
    int v = int(gid.y);
    if (u >= p.outW || v >= p.outH) return;

    int outIdx = v * p.outW + u;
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
    if (marchTSDF(sdf, weight, p, camPos, dWorld, pHit, nrm)) {
        outSamples[outIdx].pAndValid = float4(pHit, 1.0f);
        outSamples[outIdx].nAndPad = float4(nrm, 0.0f);
    } else {
        outSamples[outIdx].pAndValid = float4(0.0f);
        outSamples[outIdx].nAndPad = float4(0.0f);
    }
}

kernel void raycastLive(
    device const float* sdf [[buffer(0)]],
    device const uchar* weight [[buffer(1)]],
    device const float* rayLUTX [[buffer(2)]],
    device const float* rayLUTY [[buffer(3)]],
    device uchar4* outBGRA [[buffer(4)]],
    constant RaycastParams& p [[buffer(5)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int u = int(gid.x);
    int v = int(gid.y);
    if (u >= p.outW || v >= p.outH) return;

    int outIdx = v * p.outW + u;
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
    if (!marchTSDF(sdf, weight, p, camPos, dWorld, pHit, nrm)) {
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
