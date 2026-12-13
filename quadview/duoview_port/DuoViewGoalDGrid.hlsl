// ---- Goal D (Claude, 2026-11-18). All kernels here are compiled into separate,
// appended m4g_* DXBC; the Off (1024) kernels and their DXBC are unchanged.
//
// Switch 1: M4 fovea depth field up to 4096 texels per axis, so 1625x1435 fine
// NGX depth is conditioned ~1:1 instead of being fitted into 1024x904.
// Production Stereo V2 path only (M8 V2 policy, no per-eye M3 edges): identical
// seed (2x2 near-max at the jittered fine position, knee/cap) and identical
// constant-penalty envelope on mapped depth. Penalties are per field texel and
// already scale with 1/M4Grid, so the ramp width in screen terms is unchanged.
// Groupshared: one 16 KiB row; each of 512 lanes stages its <=8 values in
// registers (two 4096 rows would take the whole 32 KiB D3D12 limit).
// The 4096 field has two slices (one per eye). Without switch 3 both slices
// hold the same depth.
//
// Goal D controls (CPU fills them only while the 4096 path is active; the M6
// slots are otherwise unused under Stereo V2 and stay zero):
//   M6PreviousRect.x   history parity (slice pair written this frame)
//   M6PreviousRect.y   bits: 1 history valid (head nearly still), 2 history on, 4 one-sided ramp, 8 tight ramp, 16 true depth (no ramp),
//                      32 halo at background depth (slice 2 = raw knee'd seed, no envelope; read by the raster)
//   M6PreviousRect.z/w halo at background depth: full strength up to / off from this distance
//                      (float bits, engine units; switch 4 near/fade settings)
//   M6PreviousJitter.x fine jitter sign (< 0 flips the fine jitter direction)
//   M6PreviousJitter.y K: history not re-confirmed for K frames is dropped
//   M6PreviousJitter.z history search range: inverse depth of the nearest translation window
//   M6PreviousJitter.w accept radius in field texels
//   M6View/M6CurrentProjection/M6PreviousProjection/M6PreviousCrop: reprojection
groupshared float GDRow[4096];

#define GD_LANES 512u
#define GD_TILES 8u

float2 GDFineJitter() { return M2FineJitter()*(M6PreviousJitter.x<0.0 ? -1.0 : 1.0); }
uint GDFlags() { return M6PreviousRect.y; }

// Raw near-max seed (inverse engine depth) of one field texel.
float GDSeedRaw(uint2 p) {
    const float2 dimension=float2(M2FoveaRect.zw);
    const float2 local=(float2(p)+.5)/float2(M4Grid.xy);
    const float2 jit=clamp(local+GDFineJitter(),.5/dimension,1.0-.5/dimension);
    const int2 f0=int2(floor(jit*dimension-.5));
    const int2 maxPx=int2(M2FoveaRect.zw)-1;
    const int2 org=int2(M2FoveaRect.xy);
    const float invY=1.0/M1Depth.y;
    const float scale=M1Depth.z*invY;
    const float bias=-M1Depth.x*invY;
    float fine=0.0;
    [unroll] for(int fy=0;fy<=1;++fy)
        [unroll] for(int fx=0;fx<=1;++fx) {
            const int2 px=clamp(f0+int2(fx,fy),int2(0,0),maxPx)+org;
            const float inv=M2RawFoveaDepth.Load(int3(px,0))*scale+bias;
            fine=max(fine,isfinite(inv) ? inv : 0.0);
        }
    return fine;
}

// Tight bilinear-coverage-preserving 2x2 seed (Study 93, Fill=4, bit 21): same 4 NGX loads as GDSeedRaw.
// Smooth 3D weapon slopes use exact bilinear depth; cliffs snap purely to dMax iff foreground bilinear
// coverage >= threshold, else dMin (zero outward silhouette inflation, zero intermediate depth shelves).
float GDSeedTight(uint2 p) {
    const float2 dimension=float2(M2FoveaRect.zw);
    const float2 local=(float2(p)+.5)/float2(M4Grid.xy);
    const float2 jit=clamp(local+GDFineJitter(),.5/dimension,1.0-.5/dimension);
    const float2 pf=jit*dimension-.5;
    const int2 f0=int2(floor(pf));
    const float2 w=saturate(pf-float2(f0));
    const float d00=DecodeM2Depth(f0);
    const float d10=DecodeM2Depth(f0+int2(1,0));
    const float d01=DecodeM2Depth(f0+int2(0,1));
    const float d11=DecodeM2Depth(f0+int2(1,1));
    const float w00=(1.0-w.y)*(1.0-w.x), w10=(1.0-w.y)*w.x;
    const float w01=w.y*(1.0-w.x),       w11=w.y*w.x;
    const float dMax=max(max(d00,d10),max(d01,d11));
    const float farCap=1.0/max(asfloat(M6PreviousRect.w),1.e-4);
    if(dMax<=farCap) return dMax;
    const float dMin=min(min(d00,d10),min(d01,d11));
    const float dLin=w00*d00+w10*d10+w01*d01+w11*d11;
    const float wu=max(asfloat(M7ColorExtent.z),1.0);
    if(dMax-dMin<.08/wu) return dLin;
    const float mid=.5*(dMax+dMin);
    const float fgCov=w00*(d00>mid ? 1.0 : 0.0)+w10*(d10>mid ? 1.0 : 0.0)+
                      w01*(d01>mid ? 1.0 : 0.0)+w11*(d11>mid ? 1.0 : 0.0);
    const float bgMaskWU=max(asfloat(M7ColorExtent.x),1.e-4);
    const float nearTh=clamp(M7Controls.z,.20,.80);
    const float th=(dMax>1.0/bgMaskWU) ? nearTh : .35;
    return fgCov>=th ? dMax : dMin;
}

float GDKneeSeed(float fine) {
    const float knee=M1Depth.w;
    float nearDepth=fine;
    if(knee>0.0 && nearDepth>knee) {
        const float excess=nearDepth-knee;
        nearDepth=knee+excess/(1.0+excess/knee);
    }
    return knee>0.0 ? nearDepth : min(nearDepth,M1Filter.y);
}
float GDMapSeed(float fine) { return M8V2Map(GDKneeSeed(fine)); }

// Horizontal envelope of one field row. fromField: the seed was already
// written to slice 0 by the history pass (switch 2). Switch 3 (one-sided):
// per eye, keep the ramp only on the side the pull warp needs for a unique
// root (k*d' > 0, the M3 fold side) and keep the raw step on the other side.
// Tight (flag 8, with one-sided): that ramp is the narrowest the warp allows
// without folding (96% of the fold limit, on true inverse depth, no V2 map),
// so background next to near objects keeps (almost) its own depth.
void GDHorizontal(uint row, uint lane, bool fromField) {
    const uint w=M4Grid.x;
    // Uniform early-outs (constant-buffer or group values only).
    if(row>=M4Grid.y || w==0u || w>4096u) return;
    uint gdFieldW, gdFieldH, gdFieldSlices;
    M4FoveaConditioned.GetDimensions(gdFieldW, gdFieldH, gdFieldSlices);
    const bool hybrid=(GDFlags()&0x200000u)!=0u;
    const bool tight0=(GDFlags()&12u)==12u || (GDFlags()&16u)!=0u;
    const float farCap=1.0/max(asfloat(M6PreviousRect.w),1.e-4);
    const float v2Lo=max(0.0,M8Distance.y);
    const float v2Hi=max(v2Lo+1.e-6,M8Distance.x);
    const float v2Sc=max(0.10,1.0-.90*saturate(M8Effects.x));
    const float v2Sf=max(0.10,1.0-.90*saturate(M8Effects.y));
    const float v2Sm=.5*(v2Sc+v2Sf);
    const float v2InvSc=1.0/v2Sc, v2InvSf=1.0/v2Sf, v2InvSm=1.0/v2Sm;
    const float v2A=v2Lo*v2InvSf;
    const float v2B=v2A+(v2Hi-v2Lo)*v2InvSm;
    float4 seed0=0.0, seed1=0.0, far0=0.0, far1=0.0;
    [unroll] for(uint t0=0u;t0<4u;++t0) {
        const uint x=GD_LANES*t0+lane;
        if(x<w) {
            const float raw=fromField ? M4FoveaConditioned[uint3(x,row,0u)] :
                            (hybrid ? GDSeedTight(uint2(x,row)) : GDSeedRaw(uint2(x,row)));
            const float knee0=GDKneeSeed(raw);
            const float sVal=tight0 ? knee0 : (knee0<=v2Lo ? knee0*v2InvSf : (knee0<=v2Hi ? v2A+(knee0-v2Lo)*v2InvSm : v2B+(knee0-v2Hi)*v2InvSc));
            if(t0==0u) seed0.x=sVal; else if(t0==1u) seed0.y=sVal; else if(t0==2u) seed0.z=sVal; else seed0.w=sVal;
            if(hybrid) {
                const float fk=min(knee0,farCap);
                const float fVal=fk<=v2Lo ? fk*v2InvSf : (fk<=v2Hi ? v2A+(fk-v2Lo)*v2InvSm : v2B+(fk-v2Hi)*v2InvSc);
                if(t0==0u) far0.x=fVal; else if(t0==1u) far0.y=fVal; else if(t0==2u) far0.z=fVal; else far0.w=fVal;
            }
            if((GDFlags()&32u)!=0u && gdFieldSlices>=3u) M4FoveaConditioned[uint3(x,row,2u)]=knee0;
        }
    }
    [branch] if(w>2048u) {
        [unroll] for(uint t0b=4u;t0b<8u;++t0b) {
            const uint x=GD_LANES*t0b+lane;
            if(x<w) {
                const float raw=fromField ? M4FoveaConditioned[uint3(x,row,0u)] :
                                (hybrid ? GDSeedTight(uint2(x,row)) : GDSeedRaw(uint2(x,row)));
                const float knee0=GDKneeSeed(raw);
                const float sVal=tight0 ? knee0 : (knee0<=v2Lo ? knee0*v2InvSf : (knee0<=v2Hi ? v2A+(knee0-v2Lo)*v2InvSm : v2B+(knee0-v2Hi)*v2InvSc));
                if(t0b==4u) seed1.x=sVal; else if(t0b==5u) seed1.y=sVal; else if(t0b==6u) seed1.z=sVal; else seed1.w=sVal;
                if(hybrid) {
                    const float fk=min(knee0,farCap);
                    const float fVal=fk<=v2Lo ? fk*v2InvSf : (fk<=v2Hi ? v2A+(fk-v2Lo)*v2InvSm : v2B+(fk-v2Hi)*v2InvSc);
                    if(t0b==4u) far1.x=fVal; else if(t0b==5u) far1.y=fVal; else if(t0b==6u) far1.z=fVal; else far1.w=fVal;
                }
                if((GDFlags()&32u)!=0u && gdFieldSlices>=3u) M4FoveaConditioned[uint3(x,row,2u)]=knee0;
            }
        }
    }
    const bool oneSided=(GDFlags()&4u)!=0u;
    const bool tight=(GDFlags()&12u)==12u;
    const bool trueDepth=(GDFlags()&16u)!=0u;
    const uint eyes=oneSided ? 2u : 1u;
    const float limit=M1Depth.w>0.0 ? 2.0*M1Depth.w : M1Filter.y;
    const float pen=tight ? .96*M8SafeLimit() : min(M1Filter.x*M4Flags.y,M8SafeLimit());
    const float mappedLimit=tight ? limit : (limit<=v2Lo ? limit*v2InvSf : (limit<=v2Hi ? v2A+(limit-v2Lo)*v2InvSm : v2B+(limit-v2Hi)*v2InvSc));
    [branch] if(hybrid) {
        GroupMemoryBarrierWithGroupSync();
        if(lane<w) GDRow[lane]=far0.x;
        if(512u+lane<w) GDRow[512u+lane]=far0.y;
        if(1024u+lane<w) GDRow[1024u+lane]=far0.z;
        if(1536u+lane<w) GDRow[1536u+lane]=far0.w;
        [branch] if(w>2048u) {
            if(2048u+lane<w) GDRow[2048u+lane]=far1.x;
            if(2560u+lane<w) GDRow[2560u+lane]=far1.y;
            if(3072u+lane<w) GDRow[3072u+lane]=far1.z;
            if(3584u+lane<w) GDRow[3584u+lane]=far1.w;
        }
        GroupMemoryBarrierWithGroupSync();
        for(uint step=1u;step<w && float(step-1u)*pen<mappedLimit;step*=2u) {
            const float sp=float(step)*pen;
            float4 nextF0=0.0, nextF1=0.0;
            [unroll] for(uint tf1=0u;tf1<4u;++tf1) {
                const uint x=GD_LANES*tf1+lane;
                if(x<w) {
                    const float left=x>=step ? GDRow[x-step]-sp : 0.0;
                    const float right=x+step<w ? GDRow[x+step]-sp : 0.0;
                    const float v=max(GDRow[x],max(left,right));
                    if(tf1==0u) nextF0.x=v; else if(tf1==1u) nextF0.y=v; else if(tf1==2u) nextF0.z=v; else nextF0.w=v;
                }
            }
            [branch] if(w>2048u) {
                [unroll] for(uint tf1b=4u;tf1b<8u;++tf1b) {
                    const uint x=GD_LANES*tf1b+lane;
                    if(x<w) {
                        const float left=x>=step ? GDRow[x-step]-sp : 0.0;
                        const float right=x+step<w ? GDRow[x+step]-sp : 0.0;
                        const float v=max(GDRow[x],max(left,right));
                        if(tf1b==4u) nextF1.x=v; else if(tf1b==5u) nextF1.y=v; else if(tf1b==6u) nextF1.z=v; else nextF1.w=v;
                    }
                }
            }
            GroupMemoryBarrierWithGroupSync();
            if(lane<w) GDRow[lane]=nextF0.x;
            if(512u+lane<w) GDRow[512u+lane]=nextF0.y;
            if(1024u+lane<w) GDRow[1024u+lane]=nextF0.z;
            if(1536u+lane<w) GDRow[1536u+lane]=nextF0.w;
            [branch] if(w>2048u) {
                if(2048u+lane<w) GDRow[2048u+lane]=nextF1.x;
                if(2560u+lane<w) GDRow[2560u+lane]=nextF1.y;
                if(3072u+lane<w) GDRow[3072u+lane]=nextF1.z;
                if(3584u+lane<w) GDRow[3584u+lane]=nextF1.w;
            }
            GroupMemoryBarrierWithGroupSync();
        }
        if(lane<w) far0.x=GDRow[lane];
        if(512u+lane<w) far0.y=GDRow[512u+lane];
        if(1024u+lane<w) far0.z=GDRow[1024u+lane];
        if(1536u+lane<w) far0.w=GDRow[1536u+lane];
        [branch] if(w>2048u) {
            if(2048u+lane<w) far1.x=GDRow[2048u+lane];
            if(2560u+lane<w) far1.y=GDRow[2560u+lane];
            if(3072u+lane<w) far1.z=GDRow[3072u+lane];
            if(3584u+lane<w) far1.w=GDRow[3584u+lane];
        }
    }
    [loop] for(uint eye=0u;eye<eyes;++eye) {
        GroupMemoryBarrierWithGroupSync();
        if(lane<w) GDRow[lane]=seed0.x;
        if(512u+lane<w) GDRow[512u+lane]=seed0.y;
        if(1024u+lane<w) GDRow[1024u+lane]=seed0.z;
        if(1536u+lane<w) GDRow[1536u+lane]=seed0.w;
        [branch] if(w>2048u) {
            if(2048u+lane<w) GDRow[2048u+lane]=seed1.x;
            if(2560u+lane<w) GDRow[2560u+lane]=seed1.y;
            if(3072u+lane<w) GDRow[3072u+lane]=seed1.z;
            if(3584u+lane<w) GDRow[3584u+lane]=seed1.w;
        }
        GroupMemoryBarrierWithGroupSync();
        const int fold=M1Eye[eye]>=0.0 ? 1 : -1;
        for(uint step=1u;!trueDepth && step<w && float(step-1u)*pen<mappedLimit;step*=2u) {
            const float sp=float(step)*pen;
            float4 next0=0.0, next1=0.0;
            [unroll] for(uint t=0u;t<4u;++t) {
                const uint x=GD_LANES*t+lane;
                if(x<w) {
                    float v;
                    if(oneSided) {
                        const int xf=int(x)+fold*int(step);
                        const float side=(xf>=0 && xf<int(w)) ? GDRow[uint(xf)]-sp : 0.0;
                        v=max(GDRow[x],side);
                    } else {
                        const float left=x>=step ? GDRow[x-step]-sp : 0.0;
                        const float right=x+step<w ? GDRow[x+step]-sp : 0.0;
                        v=max(GDRow[x],max(left,right));
                    }
                    if(t==0u) next0.x=v; else if(t==1u) next0.y=v; else if(t==2u) next0.z=v; else next0.w=v;
                }
            }
            [branch] if(w>2048u) {
                [unroll] for(uint tb=4u;tb<8u;++tb) {
                    const uint x=GD_LANES*tb+lane;
                    if(x<w) {
                        float v;
                        if(oneSided) {
                            const int xf=int(x)+fold*int(step);
                            const float side=(xf>=0 && xf<int(w)) ? GDRow[uint(xf)]-sp : 0.0;
                            v=max(GDRow[x],side);
                        } else {
                            const float left=x>=step ? GDRow[x-step]-sp : 0.0;
                            const float right=x+step<w ? GDRow[x+step]-sp : 0.0;
                            v=max(GDRow[x],max(left,right));
                        }
                        if(tb==4u) next1.x=v; else if(tb==5u) next1.y=v; else if(tb==6u) next1.z=v; else next1.w=v;
                    }
                }
            }
            GroupMemoryBarrierWithGroupSync();
            if(lane<w) GDRow[lane]=next0.x;
            if(512u+lane<w) GDRow[512u+lane]=next0.y;
            if(1024u+lane<w) GDRow[1024u+lane]=next0.z;
            if(1536u+lane<w) GDRow[1536u+lane]=next0.w;
            [branch] if(w>2048u) {
                if(2048u+lane<w) GDRow[2048u+lane]=next1.x;
                if(2560u+lane<w) GDRow[2560u+lane]=next1.y;
                if(3072u+lane<w) GDRow[3072u+lane]=next1.z;
                if(3584u+lane<w) GDRow[3584u+lane]=next1.w;
            }
            GroupMemoryBarrierWithGroupSync();
        }
        [unroll] for(uint t3=0u;t3<4u;++t3) {
            const uint x=GD_LANES*t3+lane;
            if(x<w) {
                const float fVal=(t3==0u) ? far0.x : (t3==1u ? far0.y : (t3==2u ? far0.z : far0.w));
                const float rawV=hybrid ? max(GDRow[x],fVal) : GDRow[x];
                const float v=(tight || trueDepth) ? GDRow[x] : (rawV<=v2A ? rawV*v2Sf : (rawV<=v2B ? v2Lo+(rawV-v2A)*v2Sm : v2Hi+(rawV-v2B)*v2Sc));
                M4FoveaConditioned[uint3(x,row,eye)]=v;
                if(!oneSided && gdFieldSlices>=2u) M4FoveaConditioned[uint3(x,row,1u)]=v;
            }
        }
        [branch] if(w>2048u) {
            [unroll] for(uint t3b=4u;t3b<8u;++t3b) {
                const uint x=GD_LANES*t3b+lane;
                if(x<w) {
                    const float fVal=(t3b==4u) ? far1.x : (t3b==5u ? far1.y : (t3b==6u ? far1.z : far1.w));
                    const float rawV=hybrid ? max(GDRow[x],fVal) : GDRow[x];
                    const float v=(tight || trueDepth) ? GDRow[x] : (rawV<=v2A ? rawV*v2Sf : (rawV<=v2B ? v2Lo+(rawV-v2A)*v2Sm : v2Hi+(rawV-v2B)*v2Sc));
                    M4FoveaConditioned[uint3(x,row,eye)]=v;
                    if(!oneSided && gdFieldSlices>=2u) M4FoveaConditioned[uint3(x,row,1u)]=v;
                }
            }
        }
    }
}

[numthreads(512,1,1)]
void CSConditionM4G(uint3 group:SV_GroupID, uint lane:SV_GroupIndex) {
    GDHorizontal(group.x,lane,false);
}

// Switch 2: same horizontal pass, seed read from the history output.
[numthreads(512,1,1)]
void CSConditionM4GH(uint3 group:SV_GroupID, uint lane:SV_GroupIndex) {
    GDHorizontal(group.x,lane,true);
}

// Vertical pass (V2: linear penalty on unmapped depth), identical math to
// CSConditionM4Vertical. One slice (copied to slice 1) unless switch 3 is on.
[numthreads(512,1,1)]
void CSConditionM4GVertical(uint3 group:SV_GroupID, uint lane:SV_GroupIndex) {
    const uint h=M4Grid.y, col=group.x;
    if(col>=M4Grid.x || h==0u || h>4096u) return;
    uint gdFieldW, gdFieldH, gdFieldSlices;
    M4FoveaConditioned.GetDimensions(gdFieldW, gdFieldH, gdFieldSlices);
    // Tight one-sided ramp & Fill=4 hybrid: no vertical spreading (the warp is horizontal only).
    const float pv=((GDFlags()&12u)==12u || (GDFlags()&16u)!=0u || (GDFlags()&0x200000u)!=0u) ? 0.0 : M1Filter.z*M4Flags.z;
    const float limit=M1Depth.w>0.0 ? 2.0*M1Depth.w : M1Filter.y;
    const uint slices=(GDFlags()&4u)!=0u ? 2u : 1u;
    [loop] for(uint slice=0u;slice<slices;++slice) {
        GroupMemoryBarrierWithGroupSync();
        [loop] for(uint y0=lane;y0<h;y0+=GD_LANES)
            GDRow[y0]=M4FoveaConditioned[uint3(col,y0,slice)];
        GroupMemoryBarrierWithGroupSync();
        [branch] if(pv>0.0) {
            for(uint step=1u;step<h && float(step-1u)*pv<limit;step*=2u) {
                const float penalty=float(step)*pv;
                float4 next0=0.0, next1=0.0;
                [unroll] for(uint t1=0u;t1<4u;++t1) {
                    const uint y=GD_LANES*t1+lane;
                    if(y<h) {
                        const float above=y>=step ? GDRow[y-step]-penalty : 0.0;
                        const float below=y+step<h ? GDRow[y+step]-penalty : 0.0;
                        const float v=max(GDRow[y],max(above,below));
                        if(t1==0u) next0.x=v; else if(t1==1u) next0.y=v; else if(t1==2u) next0.z=v; else next0.w=v;
                    }
                }
                [branch] if(h>2048u) {
                    [unroll] for(uint t1b=4u;t1b<8u;++t1b) {
                        const uint y=GD_LANES*t1b+lane;
                        if(y<h) {
                            const float above=y>=step ? GDRow[y-step]-penalty : 0.0;
                            const float below=y+step<h ? GDRow[y+step]-penalty : 0.0;
                            const float v=max(GDRow[y],max(above,below));
                            if(t1b==4u) next1.x=v; else if(t1b==5u) next1.y=v; else if(t1b==6u) next1.z=v; else next1.w=v;
                        }
                    }
                }
                GroupMemoryBarrierWithGroupSync();
                if(lane<h) GDRow[lane]=next0.x;
                if(512u+lane<h) GDRow[512u+lane]=next0.y;
                if(1024u+lane<h) GDRow[1024u+lane]=next0.z;
                if(1536u+lane<h) GDRow[1536u+lane]=next0.w;
                [branch] if(h>2048u) {
                    if(2048u+lane<h) GDRow[2048u+lane]=next1.x;
                    if(2560u+lane<h) GDRow[2560u+lane]=next1.y;
                    if(3072u+lane<h) GDRow[3072u+lane]=next1.z;
                    if(3584u+lane<h) GDRow[3584u+lane]=next1.w;
                }
                GroupMemoryBarrierWithGroupSync();
            }
        }
        [loop] for(uint y3=lane;y3<h;y3+=GD_LANES) {
            M4FoveaConditioned[uint3(col,y3,slice)]=GDRow[y3];
            if(slices==1u && gdFieldSlices>=2u) M4FoveaConditioned[uint3(col,y3,1u)]=GDRow[y3];
        }
    }
}

// ---- Switch 2: temporal depth history for ALL fovea depth.
// History (u6, R32_UINT array, shared by every XR slot on the one queue):
// slices 2p / 2p+1 = kept raw seed (float bits) / age for parity p;
// slice 4 texels (0..3,0) = per-parity counters {texels, texels from history}.
// Per texel: current seed; previous kept seeds in 3x3 windows around the
// world-reprojected position at three candidate depths (rotation + translation;
// a candidate is accepted only if its own-depth reprojection lands within the
// radius). No camera-locked range (#373 headset: with M8 "transition starts"
// at ~1 m everything nearer was screen-locked and lagged head yaw). The CPU
// marks a frame valid only while the head is nearly still (reprojection moves
// the field by <= the menu limit), so pose/timing error cannot drag history.
// Output = max(current, accepted). Re-confirmed -> age 0; else age+1; dropped at age K.
RWTexture2DArray<uint> GDHistory : register(u6);
RWTexture2DArray<uint> GDHistoryAge : register(u7);
RWBuffer<uint> GDHistoryStats : register(u8);
groupshared uint GDKU[256];
groupshared uint GDM[256];
// 68_ (lossless speed-up): confirm gate as a window max. "Some texel within r has
// seed >= 0.97*best" == "max seed over the (2r+1)^2 window >= 0.97*best"; the centre
// can be included because it is tested only when cur < 0.97*best. Out-of-grid = 0
// (never passes, best > 0). Computed once per 16x16 group (separable max in
// groupshared), and only for groups where some texel has a history candidate.
#define GD_HTILE 16u
#define GD_HAPRON (GD_HTILE+30u) // confirm radius <= 15
groupshared float GDConfirmTile[GD_HAPRON*GD_HAPRON];
groupshared float GDConfirmRow[GD_HAPRON*GD_HTILE];
groupshared uint GDConfirmNeed;

// MV mode (flags 64, research 62_): DLSS motion vectors of this fine depth on t9
// (retired M6 slot; render-resolution, same extent as the fine depth). Convention
// (DLSS): previous position = current + MV*scale. M6View[0].xy = MV -> field texels
// (scale and sign included), M6View[0].zw = MV texel extent. Slices 5+2p/6+2p of the
// history hold, per texel, the motion (field texels) that went with its kept seed.
Texture2D<float2> GDMotion : register(t9);
float2 GDMotionField(uint2 p) {
    const float2 local=(float2(p)+.5)/float2(M4Grid.xy);
    const int2 ext=max(int2(M6View[0].zw),int2(1,1));
    const int2 t=clamp(int2(local*float2(ext)),int2(0,0),ext-1);
    const float2 m=GDMotion.Load(int3(t,0))*M6View[0].xy;
    return all(abs(m)<512.0) ? m : float2(0.0,0.0); // also rejects NaN
}

float2 GDPreviousCell(float2 local, float inverseDepth, out bool ok) {
    const float2 fullUv=lerp(M2Crop.xy,M2Crop.zw,local);
    const float4 p=M6CurrentProjection;
    const float4 ray=float4((2.0*fullUv.x-1.0-p.y)/p.x,(1.0-2.0*fullUv.y-p.w)/p.z,1.0,inverseDepth);
    const float3 prev=float3(dot(M6View[0],ray),dot(M6View[1],ray),dot(M6View[2],ray));
    ok=prev.z>.01;
    const float z=max(prev.z,.01);
    const float4 pp=M6PreviousProjection;
    const float2 previousUv=float2(.5+.5*(pp.x*prev.x/z+pp.y),.5-.5*(pp.z*prev.y/z+pp.w));
    const float2 uv=(previousUv-M6PreviousCrop.xy)/max(M6PreviousCrop.zw-M6PreviousCrop.xy,1.e-6);
    return uv*float2(M4Grid.xy)-.5;
}

float2 GDProjectPrevRay(float3 rr, float inverseDepth, out bool ok) {
    const float3 prev=rr+float3(M6View[0].w,M6View[1].w,M6View[2].w)*inverseDepth;
    ok=prev.z>.01;
    const float z=max(prev.z,.01);
    const float4 pp=M6PreviousProjection;
    const float2 previousUv=float2(.5+.5*(pp.x*prev.x/z+pp.y),.5-.5*(pp.z*prev.y/z+pp.w));
    const float2 uv=(previousUv-M6PreviousCrop.xy)/max(M6PreviousCrop.zw-M6PreviousCrop.xy,1.e-6);
    return uv*float2(M4Grid.xy)-.5;
}

[numthreads(16,16,1)]
void CSGoalDHistory(uint3 id:SV_DispatchThreadID, uint3 group:SV_GroupID, uint3 lt:SV_GroupThreadID, uint gi:SV_GroupIndex) {
    const uint parity=M6PreviousRect.x&1u;
    const bool valid=(GDFlags()&1u)!=0u;
    const bool mvMode=(GDFlags()&64u)!=0u;
    const bool hybrid=(GDFlags()&0x200000u)!=0u;
    const int confirmR=valid ? int((GDFlags()>>8)&15u) : 0;
    if(gi==0u) GDConfirmNeed=0u;
    GroupMemoryBarrierWithGroupSync();
    uint keep=0u, used=0u, mvQuarter=0u;
    const bool inside=id.x<M4Grid.x && id.y<M4Grid.y;
    float cur=0.0;
    float best=0.0;
    uint bestAge=0u;
    float2 bestMotion=float2(0.0,0.0);
    float2 mvNow=float2(0.0,0.0);
    [branch] if(inside) {
        [branch] if(hybrid) cur=GDSeedTight(id.xy);
        else cur=GDSeedRaw(id.xy);
        [branch] if(mvMode) {
            mvNow=GDMotionField(id.xy);
            mvQuarter=uint(min(length(mvNow),64.0)*4.0+.5);
        }
        [branch] if(valid) {
            const float2 local=(float2(id.xy)+.5)/float2(M4Grid.xy);
            const uint prevSlice=parity^1u;
            const float radius=M6PreviousJitter.w;
            const float searchNear=M6PreviousJitter.z;
            [branch] if(mvMode) {
                const int2 c0=int2(round(float2(id.xy)+mvNow));
                const uint prevMotion=2u+2u*prevSlice;
                [unroll] for(int dy=-1;dy<=1;++dy) {
                    [unroll] for(int dx=-1;dx<=1;++dx) {
                        const int2 c=c0+int2(dx,dy);
                        if(all(c>=int2(0,0)) && all(c<int2(M4Grid.xy))) {
                            const float h=asfloat(GDHistory[uint3(uint2(c),prevSlice)]);
                            if(h>best && cur<h*.97) {
                                const float2 s=float2(asfloat(GDHistory[uint3(uint2(c),prevMotion)]),
                                                      asfloat(GDHistory[uint3(uint2(c),prevMotion+1u)]));
                                if(all(abs(float2(c)-s-float2(id.xy))<=radius)) {
                                    const uint a=GDHistoryAge[uint3(uint2(c),prevSlice)];
                                    if(float(a+1u)<M6PreviousJitter.y) { best=h; bestAge=a; bestMotion=s; }
                                }
                            }
                        }
                    }
                }
            } else {
                const float2 fullUv=lerp(M2Crop.xy,M2Crop.zw,local);
                const float4 p=M6CurrentProjection;
                const float3 r=float3((2.0*fullUv.x-1.0-p.y)/p.x,(1.0-2.0*fullUv.y-p.w)/p.z,1.0);
                const float3 rr=float3(dot(M6View[0].xyz,r),dot(M6View[1].xyz,r),dot(M6View[2].xyz,r));
                const float tz=M6View[2].w;
                const uint windows=searchNear>0.0 ? 3u : 1u;
                int2 prevC0_0=int2(-99999,-99999), prevC0_1=int2(-99999,-99999);
                [loop] for(uint win=0u;win<windows;++win) {
                    bool okCenter;
                    const int2 c0=int2(round(GDProjectPrevRay(rr,searchNear*float(win)/3.0,okCenter)));
                    if(win==1u && all(c0==prevC0_0)) continue;
                    if(win==2u && (all(c0==prevC0_0) || all(c0==prevC0_1))) continue;
                    if(win==0u) prevC0_0=c0;
                    else if(win==1u) prevC0_1=c0;
                    [unroll] for(int dy=-1;dy<=1;++dy) {
                        [unroll] for(int dx=-1;dx<=1;++dx) {
                            const int2 c=c0+int2(dx,dy);
                            if(all(c>=int2(0,0)) && all(c<int2(M4Grid.xy))) {
                                const float h=asfloat(GDHistory[uint3(uint2(c),prevSlice)]);
                                const float denom=1.0-h*tz;
                                if(rr.z>.01 && denom>1.e-4) {
                                    const float dCurr=h*rr.z/denom;
                                    if(dCurr>best && cur<dCurr*.97) {
                                        bool ok=true;
                                        const float2 q=GDProjectPrevRay(rr,dCurr,ok);
                                        if(ok && all(abs(q-float2(c))<=radius)) {
                                            const uint a=GDHistoryAge[uint3(uint2(c),prevSlice)];
                                            if(float(a+1u)<M6PreviousJitter.y) { best=dCurr; bestAge=a; }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if(best>0.0 && confirmR>0) InterlockedOr(GDConfirmNeed,1u);
        }
    }
    [branch] if(confirmR>0) {
        GroupMemoryBarrierWithGroupSync();
        const bool need=GDConfirmNeed!=0u;
        const uint T=GD_HTILE+2u*uint(confirmR);
        if(need) GDConfirmTile[(uint(confirmR)+lt.y)*T+(uint(confirmR)+lt.x)]=inside ? cur : 0.0;
        const int2 origin=int2(group.xy*GD_HTILE)-int2(confirmR,confirmR);
        const uint fillCount=need ? T*T : 0u;
        [loop] for(uint i=gi;i<fillCount;i+=GD_HTILE*GD_HTILE) {
            const uint tx=i%T, ty=i/T;
            if(tx>=uint(confirmR) && tx<uint(confirmR)+GD_HTILE && ty>=uint(confirmR) && ty<uint(confirmR)+GD_HTILE) continue;
            const int2 n=origin+int2(tx,ty);
            float sv=0.0;
            [branch] if(all(n>=int2(0,0)) && all(n<int2(M4Grid.xy))) {
                [branch] if(hybrid) sv=GDSeedTight(uint2(n));
                else sv=GDSeedRaw(uint2(n));
            }
            GDConfirmTile[i]=sv;
        }
        GroupMemoryBarrierWithGroupSync();
        const uint rowCount=need ? T*GD_HTILE : 0u;
        [loop] for(uint j=gi;j<rowCount;j+=GD_HTILE*GD_HTILE) {
            const uint base=(j/GD_HTILE)*T+(j%GD_HTILE);
            float m=0.0;
            [loop] for(uint k=0u;k<=2u*uint(confirmR);++k) m=max(m,GDConfirmTile[base+k]);
            GDConfirmRow[j]=m;
        }
        GroupMemoryBarrierWithGroupSync();
        [branch] if(need && inside && best>0.0) {
            float m=0.0;
            [loop] for(uint k=0u;k<=2u*uint(confirmR);++k) m=max(m,GDConfirmRow[(lt.y+k)*GD_HTILE+lt.x]);
            if(!(m>=best*.97)) best=0.0;
        }
    }
    [branch] if(inside) {
        float outDepth=cur;
        uint age=0u;
        float2 mvKeep=mvNow;
        [branch] if(best>0.0) {
            outDepth=best;
            age=bestAge+1u;
            used=1u;
            mvKeep=bestMotion;
        }
        GDHistory[uint3(id.xy,parity)]=asuint(outDepth);
        GDHistoryAge[uint3(id.xy,parity)]=age;
        [branch] if(mvMode) {
            GDHistory[uint3(id.xy,2u+2u*parity)]=asuint(mvKeep.x);
            GDHistory[uint3(id.xy,3u+2u*parity)]=asuint(mvKeep.y);
        }
        M4FoveaConditioned[uint3(id.xy,0u)]=outDepth;
        keep=outDepth>0.0 ? 1u : 0u;
    }
    GDKU[gi]=(keep<<16u)|used;
    GDM[gi]=mvQuarter;
    GroupMemoryBarrierWithGroupSync();
    if(gi<16u) {
        uint sKU=0u, sM=0u;
        const uint b=gi*16u;
        [unroll] for(uint k=0u;k<16u;++k) { sKU+=GDKU[b+k]; sM+=GDM[b+k]; }
        GDKU[gi]=sKU; GDM[gi]=sM;
    }
    GroupMemoryBarrierWithGroupSync();
    if(gi==0u) {
        uint totKU=0u, totM=0u;
        [unroll] for(uint k=0u;k<16u;++k) { totKU+=GDKU[k]; totM+=GDM[k]; }
        InterlockedAdd(GDHistoryStats[2u*parity],totKU>>16u);
        InterlockedAdd(GDHistoryStats[2u*parity+1u],totKU&0xffffu);
        [branch] if(mvMode) InterlockedAdd(GDHistoryStats[4u+parity],totM);
        if(group.x==0u && group.y==0u) {
            GDHistoryStats[2u*(parity^1u)]=0u;
            GDHistoryStats[2u*(parity^1u)+1u]=0u;
            GDHistoryStats[4u+(parity^1u)]=0u;
        }
    }
}
