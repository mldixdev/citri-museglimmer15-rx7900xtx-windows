// What muse_window_attention and muse_full_attention leave for
// muse_merge_attention, per token: for each head and split, the mean of V
// under the split's weights as FP16 pairs in 64 words, the even channels and
// then the odd ones; and after all of them, for each head, the base-2
// logarithms of the splits' weights, in whole groups of four. sums[d] element
// i of a lane is channel 16d + 2i + lane/16 of its token's weighted sum.
// Unless valid, the logarithm is a NaN, which the merge passes on as an
// infinite scale.
void write_partial(uint token,uint head,uint split,float top,float total,bool valid) {
    uint half_row=gl_SubgroupInvocationID/16, logs=(p.splits+3)/4*4, at=p.partial+token*p.heads*(p.splits*64+logs);
    uint mean_at=(at+(head*p.splits+split)*64)/4+half_row*8;
    float inverse=total>0 ? 1.0/total : 0.0;
    [[unroll]] for(uint d=0;d<8;d++) {
        uvec4 four;
        [[unroll]] for(uint j=0;j<4;j++) four[j]=packFloat2x16(f16vec2(sums[d][2*j]*inverse,sums[d][2*j+1]*inverse));
        means[mean_at+d]=four;
    }
    if(half_row==0) values[at+p.heads*p.splits*64+head*logs+split]=valid ? floatBitsToUint(top+log2(total)) : 0x7fc00000u;
}
