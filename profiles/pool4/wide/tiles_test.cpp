#include "basalt/spec/series_draft.hpp"
#include <cassert>
#include <iostream>
#include <vector>

int main() {
    using basalt::spec::SeriesDraft;
    for (int size = 16; size <= 256; size += 4) {
        if (SeriesDraft::tile(size, size) != size) {
            std::cout << "missing width " << size << std::endl;
            return 1;
        }
        for (int r=-1; r<=260; ++r) {
            int n=SeriesDraft::tile(r,size);
            assert(!n || (n<=size && n<=r && n>=16 && n%4==0));
            if(r<16) assert(n==0);
        }
        std::vector<int32_t> out(size+1,-2), seq;
        for (int i=100; i<300; ++i) {
            seq.push_back(951);
            for (auto d:std::to_string(i)) seq.push_back(15+d-'0');
            seq.push_back(955);
        }
        SeriesDraft drafter;
        int ok=0;
        for (int i=101; i<700; ++i) {
            auto scratch=std::span(out).subspan(1,size-1);
            if (drafter.propose(std::span(seq).first(i-1),seq[i-1],15,scratch)) {
                ++ok;
                assert(std::equal(scratch.begin(),scratch.end(),seq.begin()+i));
                assert(out.front()==-2 && out.back()==-2);
            }
        }
        assert(ok>300);
    }
    std::cout<<"all 61 widths passed\n";
}
