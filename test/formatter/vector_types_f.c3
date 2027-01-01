module fmt;
import std;
const int LEN   = 4;
const bool WIDE = true;
struct Buf <Type, SIZE>
{
	Type[SIZE * 2] data;
}
alias Va = int[<4:simd>];
alias Vb = int[<LEN * 2:simd>];
alias Vc = int[<WIDE ? 8 : 4:simd>][2];
alias Vd = int[LEN * 2];
alias Ve = int**[<(LEN * 2):simd>]*;
alias Vf = List{int*}[LEN * 2]*;
alias Vg = Buf{int*, LEN * 2}*;
typedef Aligned = int[<4:simd>] @align(32);
macro char[<4>] @vec() => { 1, 2, 3, 4 };
fn int[<4:simd>] add(int[<4:simd>] a, int[<4:simd>] b) @cpufeat(env::X86_64, "avx2", "fma") @cputarget(env::X86_64, "avx2-v1") => a + b;
fn void main()
{
	int[<4:simd>] x;
	int[<*>] y = { 1, 2 };
	int[LEN * 2] z;
	int w      = z[LEN * 2 - LEN * 2];
}
