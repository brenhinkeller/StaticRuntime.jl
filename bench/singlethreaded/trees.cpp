// Binary trees: allocation of many small objects, with `malloc` and `free` (the Julia program of `programs.jl` has them collected). `trees 18`.
#include <cstdio>
#include <cstdlib>
struct N{N*l,*r;};
N* mk(int d){N*n=(N*)malloc(sizeof(N));if(d==0){n->l=n->r=0;}else{n->l=mk(d-1);n->r=mk(d-1);}return n;}
long chk(N*t){long c=1;if(t->l)c+=chk(t->l);if(t->r)c+=chk(t->r);return c;}
void fr(N*t){if(t->l)fr(t->l);if(t->r)fr(t->r);free(t);}
int main(int c,char**v){int md=atoi(v[1]);long tot=0;for(int d=4;d<=md;d+=2)for(long i=0;i<(1L<<(md-d+4));i++){N*t=mk(d);tot+=chk(t);fr(t);}printf("%ld\n",tot);}
