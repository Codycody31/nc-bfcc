# bfcc

A Brainf*ck to native Linux x86-64 ELF64 compiler, written in NC Lang.

Compiles `.bf`/`.b`/`.fck` source files directly into statically-linked ELF binaries using Linux syscalls.

## Usage

```
bfcc <file> [-o output]
```

The default output is `a.out`.

## How it works

1. Tokenizes Brainf*ck source into instructions
2. Emits x86-64 machine code (using `r12` as the tape pointer)
3. Wraps it in a raw ELF64 binary with a 30,000-byte BSS tape

## Examples

```sh
ncc build ./bfcc.nc
chmod +x ./bfcc
./bfcc examples/mandlebrot.b -o mandlebrot
./mandlebrot
```
