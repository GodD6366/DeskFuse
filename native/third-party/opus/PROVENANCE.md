# Vendored libopus

- Upstream: https://opus-codec.org/ , https://github.com/xiph/opus
- Release: v1.5.2 (published 2024-09-11)
- Source archive: https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz
- SHA-256: `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`
- License: BSD 3-Clause, see `COPYING`

`SHA256SUMS` covers every file in `opus-1.5.2/` after the single local patch.
Verify the vendored tree with:

```bash
cd native/third-party/opus && shasum -a 256 -c SHA256SUMS
```

## Local patch

`src/extensions.c` explicitly casts the pointer-difference expression for
`curr_ext.len` to `opus_int32`. The range is bounded by the Opus packet length;
this matches the field type and avoids an implicit narrowing diagnostic under
Apple Clang. All other vendored source bytes match the archive above.

## What is included

`opus-1.5.2/` contains only the floating-point library sources needed by the
DeskFuse encoder/decoder bridge:

- `include/`: public libopus headers;
- `src/`: `opus.c`, `opus_encoder.c`, `opus_decoder.c`, `repacketizer.c`,
  `extensions.c`, `analysis.c`, `mlp.c`, `mlp_data.c` and their private headers;
- `celt/`: the CELT implementation and tables (`opus_custom_demo.c` removed);
- `silk/`: the SILK implementation shared by both modes;
- `silk/float/`: the floating-point SILK encoder (x86/ARM variants removed).

Tests, demos, documentation, build system files, DNN/DRED/OSCE sources,
multistream/projection wrappers and architecture-specific assembly are not
vendored. They are not reachable from this bridge.

## Build contract

`native/macos/COpus/df_opus.c` is compiled by SwiftPM together with the sources
above, using:

```text
-DOPUS_BUILD -DFLOAT -DVAR_ARRAYS -DPACKAGE_VERSION="1.5.2" -DHAVE_LRINT -DHAVE_LRINTF -DHAVE_ALLOCA_H
```

`native/macos/COpus/vendor` is a relative symlink to this directory. SwiftPM
requires target sources to live inside the package root; the symlink keeps the
upstream tree at the documented third-party path without copying it twice.

The build does not consult Homebrew, pkg-config, `DYLD_*`, the network, or a
system-wide libopus. Updating the version means replacing this tree, updating
the checksum above, and re-running the source-only build check.
