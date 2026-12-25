// How muse_full_attention and muse_merge_attention divide what sixteen prompt
// rows see of a sliding window: whole chunks of 32 positions, from the one
// where the first row's window starts, in p.splits parts. The window and
// fifteen more positions touch (window+14)/32+2 chunks at most.
uint window_split() { return ((p.window+14)/32+2+p.splits-1)/p.splits*32; }
uint window_begin(uint first_row) { return (first_row+1>p.window ? first_row+1-p.window : 0)/32*32; }
