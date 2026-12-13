// Goal D switch 4 "halo at background depth": raw (knee'd, no envelope) fovea
// depth from slice 2 of the 4096 field, same cell math as M1ReadConditionedEye.
float GDReadRawField(float2 uv) {
    const float2 local=(uv-M2Crop.xy)/(M2Crop.zw-M2Crop.xy);
    const float2 cell=clamp(local*float2(M4Grid.xy),float2(.5,.5),float2(M4Grid.xy)-.5);
    return M4FoveaSoft.SampleLevel(LinearClamp,float3(cell/float2(M4Grid.zw),2.0),0);
}
// Fine conditioned depth of the same 4096 field (no coarse grid) and the
// coarse->fine crop blend weight M1ReadConditionedEye uses at this position.
float GDReadFineEye(float2 uv, uint eye, out float blend) {
    const float2 local=(uv-M2Crop.xy)/(M2Crop.zw-M2Crop.xy);
    const float edge=min(min(local.x,local.y),min(1.0-local.x,1.0-local.y));
    const float t=saturate(edge/max(M4Flags.w,.0001));
    blend=(all(local>0.0) && all(local<1.0)) ? t*t*(3.0-2.0*t) : 0.0;
    const float2 cell=clamp(local*float2(M4Grid.xy),float2(.5,.5),float2(M4Grid.xy)-.5);
    return M4FoveaSoft.SampleLevel(LinearClamp,float3(cell/float2(M4Grid.zw),float(eye)),0);
}
// Fill=4 (Study 93) single-row fine/raw reads: linear in X, exact texel center in Y (zero vertical shelf).
float GDReadFineRow(float u, uint yRow, uint slice) {
    const float localX=(u-M2Crop.x)/max(M2Crop.z-M2Crop.x,1.e-6);
    const float cellX=clamp(localX*float(M4Grid.x),.5,float(M4Grid.x)-.5);
    const float cellY=float(min(yRow,max(M4Grid.y,1u)-1u))+.5;
    return M4FoveaSoft.SampleLevel(LinearClamp,float3(float2(cellX,cellY)/float2(M4Grid.zw),float(slice)),0);
}
// Pure-row one-sided root solve (used only on the ~2-3% slanted vertical-cliff silhouette pixels).
float GDHybridRootRow(float2 base, uint yRow, uint eye) {
    const float k=M1Eye[eye];
    const float cap=M1Depth.w>0.0 ? 2.0*M1Depth.w : M1Filter.y;
    const float delta=k*cap;
    float lo=min(base.x,base.x+delta), hi=max(base.x,base.x+delta);
    float rLo=0.0, rHi=0.0, lastMid=0.0, lastR=0.0, prevMid=0.0, prevR=0.0;
    bool haveLo=false, haveHi=false;
    [unroll] for(uint it=0u;it<8u;++it) {
        const float mid=.5*(lo+hi);
        const float r=base.x+k*GDReadFineRow(mid,yRow,eye)-mid;
        prevMid=lastMid; prevR=lastR; lastMid=mid; lastR=r;
        if(r>0.0) { lo=mid; rLo=r; haveLo=true; }
        else      { hi=mid; rHi=r; haveHi=true; }
    }
    float root=.5*(lo+hi);
    if(haveLo && haveHi && rLo-rHi>1.e-9)
        root=lo+(hi-lo)*rLo/(rLo-rHi);
    else if(abs(lastR-prevR)>1.e-9)
        root=lastMid-lastR*(lastMid-prevMid)/(lastR-prevR);
    return saturate(clamp(root,lo,hi));
}
// Lean Fill=Off conditioned depth read (hoisted reciprocals, symmetric slice 0).
float GDReadConditionedOff(float2 uv, uint eye) {
    const float2 coarseOff=M2Sharpen.w>.5 ? float2(0.0,0.0) : M1Eye.zw;
    const float2 m1GridF=float2(M1Grid.xy);
    const float2 invM1Alloc=1.0/float2(max(M1Grid.zw,uint2(1u,1u)));
    const float2 cCell=clamp((uv+coarseOff)*m1GridF,float2(.5,.5),m1GridF-.5);
    const float coarse=M1SoftDepth.SampleLevel(LinearClamp,float3(cCell*invM1Alloc,float(eye)),0);
    [branch] if(M4Flags.x>.5 && M4Grid.x>0u && M4Grid.y>0u) {
        const float2 invCrop=1.0/max(M2Crop.zw-M2Crop.xy,1.e-6);
        const float2 local=(uv-M2Crop.xy)*invCrop;
        if(all(local>0.0) && all(local<1.0)) {
            const float edge=min(min(local.x,local.y),min(1.0-local.x,1.0-local.y));
            const float blendW=max(M4Flags.w,.0001);
            const float2 m4GridF=float2(M4Grid.xy);
            const float2 invM4Alloc=1.0/float2(max(M4Grid.zw,uint2(1u,1u)));
            const float2 fCell=clamp(local*m4GridF,float2(.5,.5),m4GridF-.5);
            const float fovea=M4FoveaSoft.SampleLevel(LinearClamp,float3(fCell*invM4Alloc,0.0),0);
            if((M6PreviousRect.y&128u)!=0u && edge>=blendW) return fovea;
            const float t=saturate(edge/blendW);
            return lerp(coarse,fovea,t*t*(3.0-2.0*t));
        }
    }
    return coarse;
}
// Lean Fill=Off warp root solve: bracket-specialized (pureFine / pureCoarse / border),
// zero per-step divides, F2/F8 bracket-overlap step selection.
float2 M1PullUvOff(float2 eyeUv, uint eye) {
    const uint row=3u*eye;
    const float3 p=float3(eyeUv,1.0);
    const float w=dot(M1Homography[row+2].xyz,p);
    const float2 base=float2(dot(M1Homography[row].xyz,p),dot(M1Homography[row+1].xyz,p))/w;
    float2 uv=base;
    const float k=M1Eye[eye];
    [branch] if((M6PreviousRect.y&0x100000u)!=0u) return saturate(base);
    [branch] if(M1Grid.x>0 && abs(k)>1.e-6) {
        const float cap=M1Depth.w>0.0 ? 2.0*M1Depth.w : M1Filter.y;
        const float delta=k*cap;
        float lo=min(base.x,base.x+delta), hi=max(base.x,base.x+delta);
        const bool gsFovea=hi>M2Crop.x && lo<M2Crop.z && base.y>M2Crop.y && base.y<M2Crop.w;
        const uint gsSteps=8u-((M6PreviousRect.y>>(gsFovea ? 12u : 16u))&7u);
        const float2 coarseOff=M2Sharpen.w>.5 ? float2(0.0,0.0) : M1Eye.zw;
        const float2 m1GridF=float2(M1Grid.xy);
        const float2 invM1Alloc=1.0/float2(max(M1Grid.zw,uint2(1u,1u)));
        const float cY=clamp((base.y+coarseOff.y)*m1GridF.y,.5,m1GridF.y-.5)*invM1Alloc.y;
        const bool m4On=M4Flags.x>.5 && M4Grid.x>0u && M4Grid.y>0u;
        const float2 invCrop=1.0/max(M2Crop.zw-M2Crop.xy,1.e-6);
        const float localY=(base.y-M2Crop.y)*invCrop.y;
        const float2 m4GridF=float2(M4Grid.xy);
        const float2 invM4Alloc=1.0/float2(max(M4Grid.zw,uint2(1u,1u)));
        const float fY=clamp(localY*m4GridF.y,.5,m4GridF.y-.5)*invM4Alloc.y;
        const float blendW=max(M4Flags.w,.0001);
        const float invBlendW=1.0/blendW;
        const float edgeY=min(localY,1.0-localY);
        const float loLocalX=(lo-M2Crop.x)*invCrop.x;
        const float hiLocalX=(hi-M2Crop.x)*invCrop.x;
        const bool fastOn=(M6PreviousRect.y&128u)!=0u;
        const bool pureFine=fastOn && m4On && edgeY>=blendW && loLocalX>=blendW && hiLocalX<=1.0-blendW;
        const bool pureCoarse=!m4On || !gsFovea;
        float rLo=0.0, rHi=0.0, lastMid=0.0, lastR=0.0, prevMid=0.0, prevR=0.0;
        bool haveLo=false, haveHi=false;
        [branch] if(pureFine) {
            [unroll] for(uint iteration=0u;iteration<8u;++iteration) {
                if(iteration>=gsSteps) break;
                const float mid=.5*(lo+hi);
                const float fX=clamp((mid-M2Crop.x)*invCrop.x*m4GridF.x,.5,m4GridF.x-.5)*invM4Alloc.x;
                const float d=M4FoveaSoft.SampleLevel(LinearClamp,float3(fX,fY,0.0),0);
                const float r=base.x+k*d-mid;
                prevMid=lastMid; prevR=lastR; lastMid=mid; lastR=r;
                if(r>0.0) { lo=mid; rLo=r; haveLo=true; }
                else      { hi=mid; rHi=r; haveHi=true; }
            }
        } else [branch] if(pureCoarse) {
            [unroll] for(uint iteration=0u;iteration<8u;++iteration) {
                if(iteration>=gsSteps) break;
                const float mid=.5*(lo+hi);
                const float cX=clamp((mid+coarseOff.x)*m1GridF.x,.5,m1GridF.x-.5)*invM1Alloc.x;
                const float d=M1SoftDepth.SampleLevel(LinearClamp,float3(cX,cY,float(eye)),0);
                const float r=base.x+k*d-mid;
                prevMid=lastMid; prevR=lastR; lastMid=mid; lastR=r;
                if(r>0.0) { lo=mid; rLo=r; haveLo=true; }
                else      { hi=mid; rHi=r; haveHi=true; }
            }
        } else {
            [unroll] for(uint iteration=0u;iteration<8u;++iteration) {
                if(iteration>=gsSteps) break;
                const float mid=.5*(lo+hi);
                const float cX=clamp((mid+coarseOff.x)*m1GridF.x,.5,m1GridF.x-.5)*invM1Alloc.x;
                const float coarse=M1SoftDepth.SampleLevel(LinearClamp,float3(cX,cY,float(eye)),0);
                float d=coarse;
                const float localX=(mid-M2Crop.x)*invCrop.x;
                if(localX>0.0 && localX<1.0 && localY>0.0 && localY<1.0) {
                    const float fX=clamp(localX*m4GridF.x,.5,m4GridF.x-.5)*invM4Alloc.x;
                    const float fovea=M4FoveaSoft.SampleLevel(LinearClamp,float3(fX,fY,0.0),0);
                    const float edge=min(min(localX,1.0-localX),edgeY);
                    if(fastOn && edge>=blendW) d=fovea;
                    else {
                        const float t=saturate(edge*invBlendW);
                        d=lerp(coarse,fovea,t*t*(3.0-2.0*t));
                    }
                }
                const float r=base.x+k*d-mid;
                prevMid=lastMid; prevR=lastR; lastMid=mid; lastR=r;
                if(r>0.0) { lo=mid; rLo=r; haveLo=true; }
                else      { hi=mid; rHi=r; haveHi=true; }
            }
        }
        float root=.5*(lo+hi);
        if(haveLo && haveHi && rLo-rHi>1.e-9)
            root=lo+(hi-lo)*rLo/(rLo-rHi);
        else if(abs(lastR-prevR)>1.e-9)
            root=lastMid-lastR*(lastMid-prevMid)/(lastR-prevR);
        uv.x=clamp(root,lo,hi);
    }
    return saturate(uv);
}
// ---- GOALD_RASTER_BODY
        // ---- Goal D switch 3 "true depth" (Claude, 2026-11-18): inside the fovea
        // the 4096 field has NO ramp, so near objects keep their exact edge and the
        // background next to them keeps its own depth. The residual can then have
        // several roots (the weapon edge AND the background behind it): scan the whole
        // bracket and take the front-most (largest inverse depth) forward-facing root,
        // i.e. the near object covers what is behind it. Disocclusion gaps are left
        // to the fill (switch 4).
        [branch] if((M6PreviousRect.y&16u)!=0u && M4Flags.x>.5 &&
                    all(base>M2Crop.xy) && all(base<M2Crop.zw)) {
            const float gdLo=min(base.x,base.x+delta), gdHi=max(base.x,base.x+delta);
            const float gdSpan=(gdHi-gdLo)/24.0;
            float gdPrevU=gdLo;
            float gdPrevD=M1ReadConditionedEye(float2(gdLo,base.y),eye);
            float gdPrevR=base.x+k*gdPrevD-gdLo;
            float gdBest=-1.0, gdA=gdLo, gdB=gdHi;
            [loop] for(uint gdI=1u;gdI<=24u;++gdI) {
                const float u=gdLo+gdSpan*float(gdI);
                const float d=M1ReadConditionedEye(float2(u,base.y),eye);
                const float r=base.x+k*d-u;
                [branch] if(gdPrevR>0.0 && r<=0.0) {
                    // Rank by the depth AT the root (3 bisections), not at the scan ends.
                    float ca=gdPrevU, cb=u;
                    [unroll] for(uint gdK=0u;gdK<3u;++gdK) {
                        const float m=.5*(ca+cb);
                        if(base.x+k*M1ReadConditionedEye(float2(m,base.y),eye)-m>0.0) ca=m; else cb=m;
                    }
                    const float cd=M1ReadConditionedEye(float2(.5*(ca+cb),base.y),eye);
                    if(cd>gdBest) { gdBest=cd; gdA=ca; gdB=cb; }
                }
                gdPrevU=u; gdPrevD=d; gdPrevR=r;
            }
            [branch] if(gdBest>=0.0) {
                [unroll] for(uint gdJ=0u;gdJ<4u;++gdJ) {
                    const float m=.5*(gdA+gdB);
                    if(base.x+k*M1ReadConditionedEye(float2(m,base.y),eye)-m>0.0) gdA=m; else gdB=m;
                }
                uv.x=.5*(gdA+gdB);
            }
        }
        // ---- Goal D switch 4 "halo at background depth" (flag 32, Claude 2026-11-18,
        // review fixes 11-18 pm). EXPERIMENTAL: the final lerp has NO fold guarantee
        // (ChatGPT reviews #368); not a headset A/B candidate until redesigned.
        // Keep the soft root but, where the FINE conditioned depth is lifted above the
        // FINE raw depth (same field; K1: no coarse/fine mix in the test, faded out
        // with the crop blend), move the source towards the root the background has
        // at its own raw depth. Every failure keeps the soft root: fixed point not
        // converged (depth step, no background root), background not found inside
        // the fine crop, mirror lands on a near object.
        [branch] if((M6PreviousRect.y&32u)!=0u && (M6PreviousRect.y&0x200000u)==0u && M4Flags.x>.5 &&
                    uv.x>M2Crop.x && uv.x<M2Crop.z && base.y>M2Crop.y && base.y<M2Crop.w) {
            const float hbRoot=uv.x;
            float hbBlend;
            const float hbF=GDReadFineEye(float2(hbRoot,base.y),eye,hbBlend);
            const float hbR=GDReadRawField(float2(hbRoot,base.y));
            // In-game distances (Liviu #373: good on the weapon, shimmer on far objects):
            // full strength while the lifted (near-object) depth is nearer than .z, fading
            // to the normal soft halo (no move) at .w; both in engine units.
            const float hbNear=asfloat(M6PreviousRect.z), hbFar=max(asfloat(M6PreviousRect.w),hbNear*1.0001+1.e-3);
            const float hbDist=1.0/max(hbF,1.e-9);
            const float hbW=hbBlend*smoothstep(.02,.15,(hbF-hbR)/max(hbF,1.e-6))*
                (1.0-smoothstep(hbNear,hbFar,hbDist));
            [branch] if(hbW>0.0) {
                const float hbDu=(M2Crop.z-M2Crop.x)/float(max(M4Grid.x,1u));
                float hbU=hbRoot, hbPrev=hbRoot;
                [unroll] for(uint hbI=0u;hbI<4u;++hbI) {
                    hbPrev=hbU;
                    hbU=base.x+k*GDReadRawField(float2(hbU,base.y));
                }
                bool hbOk=abs(hbU-hbPrev)<=hbDu && hbU>M2Crop.x && hbU<M2Crop.z;
                const float hbRaw=GDReadRawField(float2(hbU,base.y));
                [branch] if(hbOk && hbRaw>1.1*hbR) {
                    // On the near object: walk to the side whose raw depth is lower.
                    const float hbL=GDReadRawField(float2(hbU-4.0*hbDu,base.y));
                    const float hbH=GDReadRawField(float2(hbU+4.0*hbDu,base.y));
                    const float hbDir=hbH<=hbL ? 1.0 : -1.0;
                    float hbB=hbU, hbDb=hbRaw;
                    bool hbFound=false;
                    [loop] for(uint hbJ=0u;hbJ<32u;++hbJ) {
                        const float un=hbB+hbDir*hbDu;
                        if(un<=M2Crop.x || un>=M2Crop.z) break; // outside the fine crop: no background data
                        const float dn=GDReadRawField(float2(un,base.y));
                        hbFound=dn<=1.1*hbR && abs(k*(dn-hbDb))<.5*hbDu;
                        hbB=un; hbDb=dn;
                        if(hbFound) break;
                    }
                    const float hbM=2.0*hbB-hbU;
                    hbOk=hbFound && hbM>M2Crop.x && hbM<M2Crop.z &&
                         GDReadRawField(float2(hbM,base.y))<=1.1*hbR;
                    hbU=hbM;
                }
                [branch] if(hbOk) uv.x=clamp(lerp(hbRoot,hbU,hbW),0.0,1.0);
            }
        }
