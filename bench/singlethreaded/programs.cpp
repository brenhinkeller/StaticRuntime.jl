// The C++ versions of the single-threaded benchmark programs that use the library of the language (`bench/singlethreaded/run.jl`). One program is made of this file for each name,
// with `-D<NAME>` (`-DSTR`, `-DSORT`, `-DHASH`): `clang++ -O2 -std=c++11 -DSORT programs.cpp -o sort`. `trees.cpp` is the allocation benchmark.

#include <cstdio>
#include <cstdlib>
#include <string>
#include <algorithm>
#include <vector>
#include <unordered_map>
int main(int c,char**v){long n=atol(v[1]);
#ifdef STR
long s=0;for(long i=1;i<=n;i++){std::string t="x"+std::to_string(i)+"y";s+=strtol(t.substr(1,t.size()-2).c_str(),0,10);}printf("%ld\n",s);
#endif
#ifdef SORT
std::vector<long>a(n);long x=12345;for(long i=0;i<n;i++){x=(x*1103515245+12345)&0x7fffffff;a[i]=x;}std::sort(a.begin(),a.end());printf("%ld\n",a[n/2-1]);
#endif
#ifdef HASH
std::unordered_map<long,long>d;long x=12345;for(long i=1;i<=n;i++){x=(x*1103515245+12345)&0x7fffffff;d[x]=i;}long k=0;for(long i=1;i<=n;i++){auto it=d.find(i);k+=it!=d.end()&&it->second!=0;}printf("%zu %ld\n",d.size(),k);
#endif
}
