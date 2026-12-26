// The C versions of the single-threaded benchmark programs (`bench/singlethreaded/run.jl`; `bench/README.md` says what each does). One program is made of this file for each name,
// with `-D<NAME>` (`-DFIB`, ...): `clang -O2 -DFIB programs.c -o fib -lm`. Each takes its size as the first argument and prints its answer, as the Julia program of `programs.jl` does.

#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#ifdef FIB
long fib(long n){return n<2?n:fib(n-1)+fib(n-2);}
int main(int c,char**v){printf("%ld\n",fib(atol(v[1])));}
#endif
#ifdef SIEVE
int main(int c,char**v){long n=atol(v[1]);char*s=malloc(n+1);memset(s,1,n+1);s[1]=0;
for(long i=2;i*i<=n;i++)if(s[i])for(long j=i*i;j<=n;j+=i)s[j]=0;long k=0;for(long i=1;i<=n;i++)k+=s[i];printf("%ld\n",k);}
#endif
#ifdef MATMUL
int main(int c,char**v){long n=atol(v[1]);double*a=malloc(8*n*n),*b=malloc(8*n*n),*cc=calloc(n*n,8);
for(long i=1;i<=n*n;i++){a[i-1]=(i%7)+0.5;b[i-1]=(i%5)-1.5;}
for(long i=0;i<n;i++)for(long k=0;k<n;k++){double aik=a[i*n+k];for(long j=0;j<n;j++)cc[i*n+j]+=aik*b[k*n+j];}
double s=0;for(long i=0;i<n*n;i++)s+=cc[i];printf("%g\n",s);}
#endif
#ifdef MANDEL
int main(int c,char**v){long n=atol(v[1]),cnt=0;for(long py=0;py<n;py++)for(long px=0;px<n;px++){
double cr=2.0*px/n-1.5,ci=2.0*py/n-1.0,zr=0,zi=0;int k=0;
while(k<50&&zr*zr+zi*zi<=4.0){double t=zr*zr-zi*zi+cr;zi=2.0*zr*zi+ci;zr=t;k++;}cnt+=k==50;}printf("%ld\n",cnt);}
#endif
#ifdef NBODY
typedef struct{double x,y,z,vx,vy,vz,m;}B;
int main(int c,char**v){long steps=atol(v[1]);B bs[5]={{0,0,0,0,0,0,39.47},{4.84,-1.16,-0.10,0.606,2.81,-0.02,0.037},{8.34,4.12,-0.4,-1.01,1.82,0.008,0.011},{12.89,-15.11,-0.22,1.08,0.868,-0.01,0.0017},{15.37,-25.9,0.179,0.979,0.594,-0.034,0.002}};
double dt=0.01;for(long s=0;s<steps;s++){for(int i=0;i<5;i++)for(int j=i+1;j<5;j++){double dx=bs[i].x-bs[j].x,dy=bs[i].y-bs[j].y,dz=bs[i].z-bs[j].z;double d2=dx*dx+dy*dy+dz*dz,mag=dt/(d2*sqrt(d2));
bs[i].vx-=dx*bs[j].m*mag;bs[i].vy-=dy*bs[j].m*mag;bs[i].vz-=dz*bs[j].m*mag;bs[j].vx+=dx*bs[i].m*mag;bs[j].vy+=dy*bs[i].m*mag;bs[j].vz+=dz*bs[i].m*mag;}
for(int i=0;i<5;i++){bs[i].x+=dt*bs[i].vx;bs[i].y+=dt*bs[i].vy;bs[i].z+=dt*bs[i].vz;}}printf("%g\n",bs[0].x+bs[1].y);}
#endif
#ifdef COLLATZ
int main(int c,char**v){long n=atol(v[1]),best=0,bi=0;for(long i=1;i<=n;i++){long x=i,s=0;while(x!=1){x=(x&1)?3*x+1:x>>1;s++;}if(s>best){best=s;bi=i;}}printf("%ld %ld\n",bi,best);}
#endif
#ifdef MATH
int main(int c,char**v){long n=atol(v[1]);double s=0;for(long i=1;i<=n;i++){double x=i*1e-7;s+=sin(x)+exp(-x)+log(x+1)+atan(x)+sqrt(x);}printf("%g\n",s);}
#endif
