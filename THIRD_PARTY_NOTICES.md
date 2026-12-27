# Third-Party Notices

MetaFS vendors the official SQLite amalgamation under `vendor/sqlite3/` and compiles it directly into the `metafs` binary with:
- `-DSQLITE_THREADSAFE=1`
- `-DSQLITE_OMIT_LOAD_EXTENSION=1`
- `-USQLITE_ENABLE_FTS5`
- `-DSQLITE_DQS=0`

## SQLite Amalgamation (`3.55.0`)

- **License**: Public Domain ([https://www.sqlite.org/copyright.html](https://www.sqlite.org/copyright.html))
- **Version**: `3.55.0` (`version_number: 3055000`)
- **Source ID**: `2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985`
- **Upstream Archive URL**: `https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip`
- **Archive Size**: `3076745` bytes
- **Archive SHA3-256**: `d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214`
- **Archive SHA-256**: `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782`
- **`vendor/sqlite3/sqlite3.c`**: `9796105` bytes, SHA-256 `d16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a`
- **`vendor/sqlite3/sqlite3.h`**: `699967` bytes, SHA-256 `40f64c4288bb9ec835d5f8926bfcbb610e715af625d4041a4d82beaaa3945ed6`
- **Verification**: Matched against `https://www.sqlite.org/download.html` (`PRODUCT` line SHA3-256 and byte length).

No other third-party source code is vendored in this repository. Runtime dependencies use only the host OS libc and standard CLI tooling (`git`, and optionally `cargo`/`rustc`, `cmake`, `ninja`, `ccache`/`sccache`, `btrfs-progs`/`xfsprogs`).
