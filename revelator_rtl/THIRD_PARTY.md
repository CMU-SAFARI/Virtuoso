# Third-party material

## CityHash

`rtl/city_hash16.sv`, the hash in `tb/tb_main.cpp`, `boom/bench/mkimg.py` and the copy embedded in
`boom/patches/boom.patch` (all paths relative to `revelator_rtl/`) implement the 16-byte input path of CityHash64 (`HashLen0to16` followed by
`HashLen16`, with `mul = k2 + 32`). They were written for this project and checked line by line
against the reference source (google/cityhash, `src/city.cc`); they were not run against the
reference implementation's test vectors.

CityHash is distributed under the MIT licence:

    Copyright (c) 2011 Google, Inc.

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
    THE SOFTWARE.

## Chipyard, BOOM and Rocket Chip

`boom/patches/*.patch` are modifications to Chipyard 1.13.0, BOOM v3 and Rocket Chip. Those projects
are distributed under BSD-3-Clause (Chipyard, BOOM) and Apache-2.0 / BSD-3-Clause (Rocket Chip); the
patches contain context lines from them and are derivative works under the same terms.

## riscv-tests

The bare-metal kernels are linked against `crt.S`, `syscalls.c` and `test.ld` from riscv-tests
(BSD-3-Clause). Those files are not copied into this repository; the build script takes them from
the Chipyard checkout.
