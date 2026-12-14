enum ScopeShaders {
    static let sampling = """
        fragment half4 scopeSample(KinemaVertex in [[stage_in]], texture2d<half,access::read> image [[texture(0)]],
                                   constant uint &step [[buffer(0)]]) {
            uint2 tile = uint2(in.position.xy);
            // Stagger the locations to avoid synchronizing with a repeating fine texture.
            // Sample real pixels so averaging cannot introduce colors absent from the picture.
            uint2 offset = uint2(tile.x + 3 * tile.y, 3 * tile.x + 2 * tile.y) % step;
            uint2 p = min(tile * step + offset, uint2(image.get_width(), image.get_height()) - 1);
            half4 c = image.read(p);
            // Prism bins straight RGB and discards nonfinite samples.
            return c.a > 0 ? half4(c.rgb / c.a, 1) : half4(NAN, NAN, NAN, 0);
        }
        """

    static let binning = """
        kernel void scopeBin(texture2d<float,access::read> image [[texture(0)]],
            device atomic_uint *bins [[buffer(0)]],constant uint4 &u [[buffer(1)]],
            uint2 local [[thread_position_in_threadgroup]],uint2 group [[threadgroup_position_in_grid]]) {
            // For histograms, combine 1024 input pixels in threadgroup memory before touching device memory.
            threadgroup atomic_uint histogram[1024];
            uint tid=local.y*32+local.x;
            for(uint i=tid;i<1024;i+=128) atomic_store_explicit(&histogram[i],0,memory_order_relaxed);
            threadgroup_barrier(mem_flags::mem_threadgroup);
            uint2 p=group*32+local;
            for(uint j=0;j<8;j++,p.y+=4) {
                if(p.x>=image.get_width() || p.y>=image.get_height()) break;
                float4 c=image.read(p);
                if(c.a<=0 || !all(isfinite(c.rgb))) continue;
                float4 value=saturate(float4(c.rgb,kinema_luma(c.rgb)));
                uint4 index=uint4(round(value*255))*4+uint4(0,1,2,3);
                for(uint k=0;k<4;k++) if(u.w & (1u<<k))
                    atomic_fetch_add_explicit(&histogram[index[k]],1,memory_order_relaxed);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for(uint i=tid;i<1024;i+=128) {
                uint n=atomic_load_explicit(&histogram[i],memory_order_relaxed);
                if(n) atomic_fetch_add_explicit(&bins[i],n,memory_order_relaxed);
            }
        }
        kernel void scopePeak(device uint *bins [[buffer(0)]],uint i [[thread_index_in_threadgroup]]) {
            threadgroup uint levels[256];
            uint4 v=((device uint4*)bins)[i];
            levels[i]=max(max(v.x,v.y),max(v.z,v.w));
            for(uint stride=128;stride>0;stride/=2) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if(i<stride) levels[i]=max(levels[i],levels[i+stride]);
            }
            if(i==0) bins[1024]=levels[0];
        }
        """

    static let plot = """
        static float4 hits(device const uint *bins,device const uint *rgb,uint2 xy,uint4 u) {
            uint offset=xy.y*u.x+xy.x;
            if(u.z==2) return float4(0,0,0,bins[offset]);
            uint base=xy.y*u.x*3+xy.x;
            return float4(rgb[base],rgb[base+u.x],rgb[base+2*u.x],bins[offset]);
        }
        fragment half4 scopePlot(KinemaVertex in [[stage_in]],device const uint *bins [[buffer(0)]],
            constant uint4 &u [[buffer(1)]],constant float4 &area [[buffer(2)]],constant float2 &exposure [[buffer(3)]],
            device const uint *rgbBins [[buffer(4)]], texture2d<float> grid [[texture(0)]]) {
            float3 bg=grid.read(uint2(in.position.xy)).rgb;
            float2 uv=(in.position.xy-.5-area.xy)/max(area.zw-1,float2(1));
            if(any(uv<0) || any(uv>1)) return half4(half3(bg),1);
            uint lane=min(uint(3*uv.x),2u);
            if(u.z==1) uv.x=clamp(uv.x*3-lane,0.0,1.0);
            float2 pos=uv*float2(u.xy-1);
            float4 trace=0;
            if(u.z==3) {
                uint bin=uint(round(uv.x*255));
                float4 counts=float4(((device const uint4*)bins)[bin]);
                float4 height=log2(1+counts)/max(1.0,log2(1.0+bins[1024]));
                float4 offset=(height-(1-uv.y))*area.w;
                // Translucent fills keep overlapping channels readable; emphasize their contours.
                trace=step(0.5,counts)*exposure.x*(.23*saturate(offset+1)+.7*saturate(1-abs(offset)));
            } else {
                uint2 p=uint2(pos),q=min(p+1,u.xy-1);
                float2 f=fract(pos);
                float4 v=mix(mix(hits(bins,rgbBins,p,u),hits(bins,rgbBins,uint2(q.x,p.y),u),f.x),
                             mix(hits(bins,rgbBins,uint2(p.x,q.y),u),hits(bins,rgbBins,q,u),f.x),f.y);
                trace=1-exp(-exposure.x*sqrt(v*(u.x*u.y)/exposure.y));
            }
            if(u.z==1) trace*=float4(lane==0,lane==1,lane==2,0);
            float3 rgb=trace.r*float3(1,.19,.15)+trace.g*float3(.12,.95,.27)+trace.b*float3(.22,.43,1)
                +trace.a*(u.z==2 ? float3(.4,1,.68) : float3(.82,.87,.9));
            return half4(half3(bg+(1-bg)*saturate(rgb)),1);
        }
        """
}
