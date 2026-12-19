#include "basalt/core/stream_ledger.hpp"
#include <algorithm>
#include <array>
#include <cassert>
#include <iostream>
#include <random>
using basalt::core::StreamLedger;

bool brute(StreamLedger a, int64_t cap) {
    if (a.used>cap || a.count<0) return false;
    if (!a.count) return true;
    for (int i=0;i<a.count;++i) {
        const auto s=a.slots[i];
        if (s.end-s.held>cap-a.used) continue;
        auto b=a;
        b.used-=s.held;
        b.slots[i]=b.slots[--b.count];
        if (brute(b,cap)) return true;
    }
    return false;
}
int main() {
    constexpr int64_t M=1048576;
    StreamLedger s;
    assert(s.safe(M));
    assert(s.reserve(16384,M,0,M)==M);
    assert(s.reserve(16384,M,4096,M)==20480);
    s.add(20480,M);
    assert(s.reserve(100,M,4096,M)==0);
    assert(s.reserve(100,124,4096,M)==124);
    for (int i=1;i<16;++i) {
        const auto next=s.reserve(65536,M,4096,3*M);
        assert(next==69632);
        s.add(next,M);
    }
    for(int i=0;i<2;++i) {
        assert(s.reserve(M-300,M,4096,4*M)==M);
        s.add(M,M);
    }
    assert(s.safe(4*M) && !s.safe(3*M));
    assert(!s.reserve(M-1,M,4096,4*M));
    assert(StreamLedger::quantum(.5)==-1 && StreamLedger::quantum(512)==-1);
    for (int n=1;n<=64;n*=2) assert(StreamLedger::quantum(n)==1024*n);
    std::mt19937 g(37833);
    for (int t=0;t<100000;++t) {
        StreamLedger a;
        const int count=1+(g()%7), cap=64+g()%128;
        for (int i=0;i<count;++i) {
            const int hold=1+(g()%27);
            a.add(hold,hold+g()%(65-hold));
        }
        assert(a.safe(cap)==brute(a,cap));
        const int end=1+g()%64, prompt=g()%end;
        const auto proposed=a.reserve(prompt,end,4,cap);
        a.add(std::min(end,prompt+4),end);
        assert(bool(proposed)==brute(a,cap));
    }
    std::cout<<"lease safety: 100000 finish-order checks passed\n";
}
