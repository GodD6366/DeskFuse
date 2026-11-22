# Local patches

Only one change is applied to the vendored libopus 1.5.2 sources. Everything
else is byte-identical to the upstream tarball whose SHA-256 is recorded in
`PROVENANCE.md`.

```diff
--- a/src/extensions.c
+++ b/src/extensions.c
@@ -173,7 +173,7 @@
          if (count == *nb_extensions)
          {
              return OPUS_BUFFER_TOO_SMALL;
          }
-         curr_ext.len = curr_data - curr_ext.data - header_size;
+         curr_ext.len = (opus_int32)(curr_data - curr_ext.data - header_size);
          curr_ext.data += header_size;
          extensions[count++] = curr_ext;
      }
```

`curr_ext.len` is an `opus_int32`; the explicit cast documents the bounded
packet-size conversion and keeps the SwiftPM build free of
`-Wshorten-64-to-32`.
